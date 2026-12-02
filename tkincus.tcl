#!/usr/bin/env wish
# tkincus — a minimal virt-manager-like GUI for Incus on several machines.
#
# How it works
#   * Everything goes through the `incus` command-line client; its JSON
#     output is parsed with tcllib's json package.
#   * A "connection" is either
#       - an incus remote from the client configuration (`incus remote list`),
#       - or an SSH host from cfg(hostsfile): its commands run as
#         `ssh host incus ...`, where the host is its own "local:" remote.
#   * Commands never block the GUI: [go] runs a proc as a coroutine, and
#     inside it [incus] yields until the command has finished.
#   * Tree rows: a connection has the id "conn", an instance "conn/project/name".
#
# Preferences (Edit > Preferences…) are saved in ~/.config/tkincus/config,
# SSH hosts in ~/.config/tkincus/hosts ($XDG_CONFIG_HOME is respected).

package require Tk 8.6
package require json

# ------------------------------------------------------ configuration, state

set confdir [file join [expr {[info exists ::env(XDG_CONFIG_HOME)]
                               ? $::env(XDG_CONFIG_HOME) : "$::env(HOME)/.config"}] tkincus]
array set cfg [list \
    incus       incus \
    term        "xterm -e" \
    ssh         ssh \
    interval    30 \
    allprojects 0 \
    showlog     1 \
    conffile    $confdir/config \
    hostsfile   $confdir/hosts \
    rundir      [expr {[info exists ::env(XDG_RUNTIME_DIR)]
                       ? "$::env(XDG_RUNTIME_DIR)/tkincus" : "/tmp/tkincus-$::tcl_platform(user)"}] \
    timeout     20000]
set PREFS {incus term ssh interval allprojects showlog}   ;# saved in cfg(conffile)

set hosts {}          ;# SSH hosts: name -> {dest ssh-destination sock incus-socket}
array set busy {}     ;# connection -> 1, or "again", while it is being refreshed
array set images {}   ;# connection -> image aliases offered for new instances
array set win {}      ;# instance id -> its details window
array set form {}     ;# variables of form dialogs: "$w,$key"
set instbuttons {}    ;# toolbar buttons that need a selected instance
set ops {}            ;# running actions: id -> text of the activity indicator
set seq 0             ;# counter for unique widget and directory names
set jobseq 0          ;# counter for coroutine names
set iconfile [file join [file dirname [file normalize [info script]]] docs icon.png]

# ------------------------------------------------------------------- helpers

# Get a value from parsed JSON; "" for missing keys and null.
proc jget {d args} {
    if {[catch {dict get $d {*}$args} v] || $v eq "null"} { return "" }
    return $v
}

proc human {bytes} {
    set i 0
    while {$bytes >= 1024 && $i < 4} { set bytes [expr {$bytes / 1024.0}]; incr i }
    format "%.1f %s" $bytes [lindex {B KiB MiB GiB TiB} $i]
}

proc firstline {s} { lindex [split [string trim $s] \n] 0 }

proc log {msg} {
    .log configure -state normal
    .log insert end "[clock format [clock seconds] -format %T]  $msg\n"
    .log see end
    .log configure -state disabled
}

# Toplevel to use as parent for dialogs: the one with the focus.
proc dialog_parent {} {
    set f [focus]
    expr {$f eq "" ? "." : [winfo toplevel $f]}
}

proc fail {what err} {
    log "FAILED: $what: [firstline $err]"
    tk_messageBox -parent [dialog_parent] -icon error -title tkincus \
        -message "$what failed" -detail $err
}

proc confirm {message detail} {
    expr {[tk_messageBox -parent [dialog_parent] -icon warning -type yesno \
               -default no -title tkincus -message $message -detail $detail] eq "yes"}
}

# ---------------------------------------------------------- running commands

# Run a proc as a coroutine, so that it can use [run] and [incus].
proc go {args} { coroutine ::job[incr ::jobseq] {*}$args }

# Inside a coroutine: run `?-t ms? ?-in data? ?-progress cmd? argv...`
# without blocking the GUI; -t kills it after ms, -in feeds data to stdin,
# -progress calls cmd with each new last line of output (incus writes its
# progress, e.g. "Retrieving image: rootfs: 45%", as \r-separated lines).
# Returns {ok output}:
# on success stdout, on failure the error message (stderr).  stderr goes to
# a file, so warnings (e.g. incus's first-run notice, ssh's) never end up
# in output that is parsed as JSON.
proc run {args} {
    set redirect [list < /dev/null]
    set timeout 0
    set progress ""
    while {[lindex $args 0] in {-t -in -progress}} {
        set args [lassign $args opt val]
        switch -- $opt {
            -t        { set timeout $val }
            -in       { set redirect [list << $val] }
            -progress { set progress $val }
        }
    }
    set errfile $::cfg(rundir)/stderr-[incr ::seq]
    if {[catch {open |[list {*}$args {*}$redirect 2> $errfile] r} fh]} {
        file delete $errfile
        return [list 0 $fh]
    }
    fconfigure $fh -blocking 0
    fileevent $fh readable [info coroutine]
    set start [clock milliseconds]
    set timer ""
    if {$timeout} {
        set timer [after $timeout [list catch [list exec kill {*}[pid $fh]]]]
    }
    set out ""
    while {![eof $fh]} {
        yield
        set chunk [read $fh]
        append out $chunk
        set lines [regexp -all -inline {[^\r\n]*[^\s][^\r\n]*} $chunk]
        if {$progress ne "" && [llength $lines]} { {*}$progress [string trim [lindex $lines end]] }
    }
    after cancel $timer
    fconfigure $fh -blocking 1
    set ok [expr {![catch {close $fh} err]}]
    set f [open $errfile]
    set stderr [string trim [read $f]]
    close $f
    file delete $errfile
    if {$ok} {
        return [list 1 $out]
    } elseif {$timeout && [clock milliseconds] - $start >= $timeout} {
        return [list 0 "timeout after [expr {$timeout / 1000}] s"]
    }
    foreach msg [list $stderr [string trim $out] $err] {
        if {$msg ne ""} { return [list 0 $msg] }
    }
}

proc is_ssh {conn} { dict exists $::hosts $conn }

# The remote name under which the incus CLI serving conn knows it.
proc ref {conn} { expr {[is_ssh $conn] ? "local" : $conn} }

# incus CLI arguments addressing instance id.
proc target {id} {
    lassign [split $id /] conn p n
    list [ref $conn]:$n --project $p
}

proc conn_of {id} { lindex [split $id /] 0 }

# ssh argv; options in opts come first, so they override the defaults.  One
# shared connection per host, closed after 10 idle minutes.
proc ssh_cmd {opts dest args} {
    list {*}$::cfg(ssh) {*}$opts -o BatchMode=yes -o ConnectTimeout=5 \
        -o ServerAliveInterval=15 -o ControlMaster=auto \
        -o ControlPath=$::cfg(rundir)/%C -o ControlPersist=10m $dest {*}$args
}

# Close the shared ssh connection of SSH host conn, if open.  This only
# talks to the local control socket, so it returns at once.
proc ssh_close {conn} {
    set argv [ssh_cmd {-O exit} [dict get $::hosts $conn dest]]
    if {![catch {exec {*}$argv 2>@1}]} { log "closed the ssh connection of $conn" }
}

# Quote words for the remote shell, which gets ssh's command as one string.
proc shquote {args} {
    join [lmap w $args {string cat ' [string map [list ' {'\''}] $w] '}]
}

# argv running `incus args...` for connection conn: locally, or on the SSH
# host via ssh (tty: allocate a terminal, for shells and consoles).
proc incus_argv {conn tty args} {
    if {![is_ssh $conn]} { return [list {*}$::cfg(incus) {*}$args] }
    ssh_cmd [expr {$tty ? "-t" : ""}] [dict get $::hosts $conn dest] \
        [shquote incus {*}$args]
}

# Inside a coroutine: run `incus args...` for conn (conn "" = locally), with
# the options of [run].  Returns {ok output}.
proc incus {args} {
    set opts {}
    while {[lindex $args 0] in {-t -in -progress}} {
        set args [lassign $args opt val]
        lappend opts $opt $val
    }
    set args [lassign $args conn]
    set via [expr {[is_ssh $conn] ? "   (on $conn via ssh)" : ""}]
    log "\$ incus [join $args]$via"
    run {*}$opts {*}[incus_argv $conn 0 {*}$args]
}

# Inside a coroutine: read-only incus command, with timeout.
proc incus_get {conn args} { incus -t $::cfg(timeout) $conn {*}$args }

# Like [incus_get] for JSON output: returns {ok dict}, or {0 error}.
proc incus_json {conn args} {
    lassign [incus_get $conn {*}$args] ok out
    if {$ok && [catch {json::json2dict $out} out]} { set ok 0 }
    list $ok $out
}

# Inside a coroutine: run an incus command for an action on conn, log or
# report the outcome, refresh conn.  Returns 1 on success.
proc act_run {conn what args} {
    set op [incr ::seq]
    activity $op "$what…"
    lassign [incus -progress [list activity $op] $conn {*}$args] ok out
    activity $op ""
    if {$ok} { log "ok: $what" } else { fail $what $out }
    refresh $conn
    return $ok
}

# Activity indicator in the toolbar: text of running action op (its last
# line of output, or what it does), "" when it has finished.
proc activity {op text} {
    if {$text eq ""} { dict unset ::ops $op } else { dict set ::ops $op $text }
    set n [dict size $::ops]
    if {$n == 0} {
        .tb.busy stop
        pack forget .tb.busy .tb.busytext
        return
    }
    .tb.busytext configure -text "[lindex [dict values $::ops] 0][expr {$n > 1 ? " (+[incr n -1])" : ""}]"
    if {[winfo manager .tb.busy] eq ""} {
        pack .tb.busy .tb.busytext -side right -padx 4
        .tb.busy start
    }
}

# Start a program in the background (terminals, VGA console).
proc spawn {args} {
    log "\$ [join $args]"
    if {[catch {exec {*}$args < /dev/null >& /dev/null &} err]} {
        fail "starting [lindex $args 0]" $err
    }
}

# --------------------------------------------------------------- connections

# SSH hosts file, one host per line:  name  ssh-destination  ?incus-socket?
proc load_hosts {} {
    set ::hosts {}
    if {[catch {open $::cfg(hostsfile)} f]} return
    foreach line [split [read $f] \n] {
        lassign [regexp -all -inline {\S+} $line] name dest sock
        if {$dest eq "" || [string match #* $name]} continue
        if {$sock eq ""} { set sock /var/lib/incus/unix.socket }
        dict set ::hosts $name [dict create dest $dest sock $sock]
    }
    close $f
}

proc save_hosts {} {
    file mkdir [file dirname $::cfg(hostsfile)]
    set f [open $::cfg(hostsfile) w]
    puts $f "# tkincus SSH hosts:  name  ssh-destination  incus-socket"
    dict for {name h} $::hosts {
        puts $f "$name [dict get $h dest] [dict get $h sock]"
    }
    close $f
}

proc refresh_all {} { go reload_connections }

# Coroutine: sync the top-level rows with remotes and SSH hosts, refresh all.
proc reload_connections {} {
    lassign [incus_json "" remote list --format json] ok remotes
    if {!$ok} {
        log "remote list failed: [firstline $remotes]"
        set remotes {}
    }
    set conns {}
    foreach name [lsort -dictionary [dict keys $remotes]] {
        if {[jget $remotes $name Protocol] eq "incus"} {
            dict set conns $name [jget $remotes $name Addr]
        }
    }
    load_hosts
    dict for {name h} $::hosts {
        if {[dict exists $conns $name]} {
            log "SSH host $name ignored: an incus remote has the same name"
            dict unset ::hosts $name
        } else {
            dict set conns $name "ssh [dict get $h dest]"
        }
    }
    foreach conn [.tree children {}] {
        if {![dict exists $conns $conn]} { .tree delete $conn }
    }
    dict for {conn addr} $conns {
        if {![.tree exists $conn]} {
            .tree insert {} end -id $conn -text $conn -open 1 -tags conn \
                -values [list … "" $addr]
        }
        refresh $conn
    }
}

# Refresh one connection; if it is already being refreshed, again afterwards.
proc refresh {conn} {
    if {[info exists ::busy($conn)]} {
        set ::busy($conn) again
        return
    }
    set ::busy($conn) 1
    go refresh_conn $conn
}

proc refresh_conn {conn} {
    try {
        set argv [list list [ref $conn]: --format json]
        if {$::cfg(allprojects)} { lappend argv --all-projects }
        lassign [incus_json $conn {*}$argv] ok instances
        if {![.tree exists $conn]} return
        if {!$ok} {
            mark_offline $conn $instances
            return
        }
        fill_conn $conn $instances
        lassign [incus_json $conn query [ref $conn]:/1.0/resources] ok res
        if {$ok && [.tree exists $conn]} {
            .tree set $conn mem "[human [jget $res memory used]] / [human [jget $res memory total]]"
            .tree set $conn cpu "[jget $res cpu total] cores"
        }
    } finally {
        set again [expr {$::busy($conn) eq "again"}]
        unset ::busy($conn)
        if {$again} { refresh $conn }
    }
}

proc mark_offline {conn err} {
    .tree item $conn -tags {conn offline}
    .tree set $conn status offline
    foreach item [.tree children $conn] { .tree item $item -tags offline }
    log "$conn: [firstline $err]"
}

# Replace the instance rows of conn, keeping the selection.
proc fill_conn {conn instances} {
    set sel [.tree selection]
    .tree delete [.tree children $conn]
    set running 0
    foreach row [lsort -dictionary -index 0 [lmap i $instances {inst_row $conn $i}]] {
        lassign $row id name status values
        .tree insert $conn end -id $id -text $name -values $values -tags [list $status]
        if {$status eq "Running"} { incr running }
    }
    .tree item $conn -text "$conn  ($running/[llength $instances])" -tags conn
    .tree set $conn status online
    .tree selection set [lmap id $sel {expr {[.tree exists $id] ? $id : [continue]}}]
}

# Instance JSON -> {id label status {column values}}.
proc inst_row {conn inst} {
    set ips {}
    dict for {ifname iface} [jget $inst state network] {
        if {$ifname eq "lo"} continue
        foreach a [jget $iface addresses] {
            if {[jget $a family] eq "inet" && [jget $a scope] eq "global"} {
                lappend ips [jget $a address]
            }
        }
    }
    set status [jget $inst status]
    set used   [jget $inst state memory usage]
    set mem    [expr {$status eq "Running" && $used > 0 ? [human $used] : "—"}]
    set limit  [jget $inst expanded_config limits.memory]
    if {$limit ne ""} { append mem " / $limit" }
    set cpu    [jget $inst expanded_config limits.cpu]
    set type   [expr {[jget $inst type] eq "virtual-machine" ? "VM" : "CT"}]
    set p      [jget $inst project]
    set n      [jget $inst name]
    set label  [expr {$p eq "default" ? $n : "$n ($p)"}]
    set state  [string trim "[jget $::STATE_GLYPHS $status] $status"]
    list $conn/$p/$n $label $status [list $state $type [join $ips ", "] $mem \
        [expr {$cpu eq "" ? "—" : $cpu}]]
}

# --------------------------------------------------------------- main window

# Actions: label, toolbar glyph, where, menu, command.
# where: t = toolbar, d = in the drop-down next to the previous toolbar
# button, i = instance menu (needs a selected instance), c = connection menu.
# menu: menu of the menu bar ("-" = none).  "-" as label is a separator.
set ACTIONS [subst -nocommands -novariables {
    New…                \u271a  tc  File      act_launch
    "Add SSH host…"     {}      c   File      act_add_host
    "Remove SSH host…"  {}      c   File      act_remove_host
    -                   {}      {}  File      {}
    Quit                {}      {}  File      quit
    -                   {}      t   -         {}
    Open                \u2139  ti  Edit      act_details
    Settings…           {}      i   Edit      act_settings
    Start               \u25b6  ti  Instance  {act start}
    Pause               \u2016  ti  Instance  {act pause}
    Resume              {}      i   Instance  {act resume}
    Stop                \u25a0  ti  Instance  {act stop}
    Restart             {}      di  Instance  {act restart}
    "Force stop"        {}      di  Instance  {act stop --force}
    -                   {}      ti  Instance  {}
    Shell               \u276f  ti  Instance  act_shell
    Console             \u25a3  ti  Instance  act_console
    -                   {}      i   -         {}
    Delete…             {}      i   Edit      act_delete
    -                   {}      {}  Edit      {}
    Preferences…        {}      {}  Edit      act_preferences
    Refresh             {}      c   View      refresh_all
}]
set ACCELERATORS {New… Ctrl+N Quit Ctrl+Q Open Enter Delete… Del Refresh F5}

# Symbol shown before the state of an instance.
set STATE_GLYPHS [subst {Running \u25b6 Stopped \u25a0 Frozen \u2016 Error \u2716}]

set version 0.1.0

# Relative column widths: on resize every column gets its share of the width.
set COLUMN_WEIGHTS {#0 3  status 2  type 1  ipv4 4  mem 4  cpu 2}

proc build {} {
    wm title . tkincus
    wm geometry . 1150x650
    ttk::style configure Treeview -rowheight [expr {[font metrics TkDefaultFont -linespace] + 6}]
    option add *tearOff 0

    # menu bar, toolbar and context menus, from ACTIONS
    menu .mb
    . configure -menu .mb
    foreach name {File Edit Instance View Help} {
        .mb add cascade -label $name -underline 0 -menu [menu .mb.[string tolower $name]]
    }
    ttk::frame .tb -padding 4
    ttk::progressbar .tb.busy -mode indeterminate -length 80
    ttk::label .tb.busytext -width 50
    menu .instmenu
    menu .connmenu
    foreach {label glyph where menu cmd} $::ACTIONS {
        if {[string match *t* $where]} {
            if {$label eq "-"} {
                pack [ttk::separator .tb.s[incr ::seq] -orient vertical] -side left -fill y -padx 4
            } else {
                set b [ttk::button .tb.b[incr ::seq] -text [string trim "$glyph $label"] \
                           -command $cmd -style Toolbutton]
                pack $b -side left
                if {[string match *i* $where]} { lappend ::instbuttons $b }
            }
        }
        if {[string match *d* $where]} {
            if {![winfo exists .tb.more]} {
                ttk::menubutton .tb.more -text \u25be -style Toolbutton -menu .tb.more.m
                menu .tb.more.m
                pack .tb.more -side left
                lappend ::instbuttons .tb.more
            }
            menu_item .tb.more.m $label $cmd
        }
        if {[string match *i* $where]} { menu_item .instmenu $label $cmd }
        if {[string match *c* $where]} { menu_item .connmenu $label $cmd }
        if {$menu ne "-"} { menu_item .mb.[string tolower $menu] $label $cmd }
    }
    .mb.view add checkbutton -label "All projects" -variable cfg(allprojects) \
        -command {save_prefs; refresh_all}
    .mb.view add cascade -label Auto-refresh -menu [menu .mb.view.auto]
    foreach s {0 10 30 60} {
        .mb.view.auto add radiobutton -label [expr {$s ? "$s s" : "Off"}] \
            -variable cfg(interval) -value $s -command save_prefs
    }
    .mb.view add checkbutton -label "Show log" -variable cfg(showlog) \
        -command {save_prefs; show_log}
    .mb.help add command -label About -command about

    # instance tree
    ttk::frame .main
    ttk::treeview .tree -columns {status type ipv4 mem cpu} \
        -selectmode extended -yscrollcommand {.main.y set}
    ttk::scrollbar .main.y -command {.tree yview}
    foreach {col title} {#0 Name status State type Type ipv4 IPv4
                         mem "Memory (used / limit)" cpu CPU} {
        .tree heading $col -text $title -anchor w
        .tree column $col -anchor w -minwidth 40
    }
    .tree tag configure conn    -font TkHeadingFont
    .tree tag configure offline -foreground gray50
    .tree tag configure Running -foreground forestgreen
    .tree tag configure Stopped -foreground gray45
    .tree tag configure Frozen  -foreground steelblue
    .tree tag configure Error   -foreground firebrick
    grid .tree .main.y -in .main -sticky nsew
    grid columnconfigure .main 0 -weight 1
    grid rowconfigure .main 0 -weight 1

    # command log
    text .log -height 6 -font TkFixedFont -state disabled -wrap none

    pack .tb -fill x
    pack .log -side bottom -fill x
    pack .main -fill both -expand 1

    bind .tree <Configure> {resize_columns %w}
    bind .tree <<TreeviewSelect>> update_buttons
    bind .tree <Double-1> { if {[string match */* [%W identify item %x %y]]} { act_details; break } }
    bind .tree <Return> act_details
    bind .tree <Delete> act_delete
    bind .tree <Button-3> { popup %x %y %X %Y }
    bind . <F5> refresh_all
    bind . <Control-n> act_launch
    bind . <Control-q> quit
    wm protocol . WM_DELETE_WINDOW quit
    update_buttons
}

# Add a command (or, for label "-", a separator) to menu m.
proc menu_item {m label cmd} {
    if {$label ne "-"} {
        $m add command -label $label -command $cmd -accelerator [jget $::ACCELERATORS $label]
    } elseif {[$m index end] ne "none"} {
        $m add separator
    }
}

proc show_log {} {
    if {$::cfg(showlog)} { pack .log -side bottom -fill x -before .main } else { pack forget .log }
}

proc about {} {
    tk_messageBox -parent . -icon info -title "About tkincus" -message "tkincus $::version" \
        -detail "virt-manager-like Tk GUI for Incus\n\ngithub.com/wert310/tkincus"
}

proc resize_columns {width} {
    set total [tcl::mathop::+ {*}[dict values $::COLUMN_WEIGHTS]]
    dict for {col weight} $::COLUMN_WEIGHTS {
        .tree column $col -width [expr {max(40, ($width - 4) * $weight / $total)}]
    }
}

proc popup {x y X Y} {
    set item [.tree identify item $x $y]
    if {$item eq ""} return
    if {$item ni [.tree selection]} { .tree selection set $item }
    tk_popup [expr {[string match */* $item] ? ".instmenu" : ".connmenu"}] $X $Y
}

# Selected instance ids (connection rows are ignored).
proc selected {} { lsearch -all -inline [.tree selection] */* }

proc update_buttons {} {
    set state [expr {[llength [selected]] ? "!disabled" : "disabled"}]
    foreach b $::instbuttons { $b state $state }
}

# Icon of all windows: docs/icon.png (made from docs/icon.svg) next to the script.
proc set_icon {} {
    if {[catch {wm iconphoto . -default [image create photo -file $::iconfile]} err]} {
        log "no window icon: [firstline $err]"
    }
}

proc autorefresh {} {
    set s $::cfg(interval)
    if {[string is integer -strict $s] && $s > 0} { refresh_all } else { set s 5 }
    after [expr {$s * 1000}] autorefresh
}

# ------------------------------------------------------------------- actions

proc act {verb args} {
    foreach id [selected] {
        go act_run [conn_of $id] "$verb $id" $verb {*}[target $id] {*}$args
    }
}

proc act_delete {} {
    set ids [selected]
    if {![llength $ids] || ![confirm "Delete [llength $ids] instance(s)?" \
            "[join $ids \n]\n\nRunning instances are force-stopped."]} return
    foreach id $ids {
        go act_run [conn_of $id] "delete $id" delete --force {*}[target $id]
    }
}

proc act_shell {} { foreach id [selected] { open_shell $id } }
proc act_console {} { foreach id [selected] { open_console $id } }

proc open_shell {id} {
    set sh {command -v bash >/dev/null && exec bash -l || exec sh -l}
    spawn {*}$::cfg(term) {*}[incus_argv [conn_of $id] 1 exec {*}[target $id] -- sh -c $sh]
}

# Graphical console for VMs, text console in a terminal for containers.
proc open_console {id} {
    set conn [conn_of $id]
    if {[.tree set $id type] ne "VM"} {
        spawn {*}$::cfg(term) {*}[incus_argv $conn 1 console {*}[target $id]]
    } elseif {[auto_execok remote-viewer] eq "" && [auto_execok spicy] eq ""} {
        fail "VGA console" "Install remote-viewer (virt-viewer) or spicy."
    } elseif {[is_ssh $conn]} {
        go vga_over_ssh $id
    } else {
        spawn {*}[incus_argv $conn 0 console {*}[target $id] --type=vga]
    }
}

# Coroutine: VGA console of VM id on an SSH host.  The local incus client
# reaches the host's incus socket through a socket forward added to the
# shared ssh connection, with a throw-away client configuration.
proc vga_over_ssh {id} {
    lassign [split $id /] conn p n
    set dest [dict get $::hosts $conn dest]
    set dir $::cfg(rundir)/vga-[incr ::seq]
    set forward [list -L $dir/incus.sock:[dict get $::hosts $conn sock]]
    file mkdir $dir
    set f [open $dir/config.yml w]
    puts $f "remotes:\n  host:\n    addr: unix://$dir/incus.sock\n    protocol: incus"
    close $f
    # The first command makes sure the shared connection is up.
    foreach argv [list [ssh_cmd {} $dest true] [ssh_cmd [list -O forward {*}$forward] $dest]] {
        log "\$ [join $argv]"
        lassign [run {*}$argv] ok out
        if {!$ok} break
    }
    if {$ok} {
        log "\$ incus console $conn:$n --type=vga   (through the forward)"
        lassign [run env INCUS_CONF=$dir [lindex $::cfg(incus) end] \
                     console host:$n --project $p --type=vga] ok out
        run {*}[ssh_cmd [list -O cancel {*}$forward] $dest]
    }
    if {!$ok} { fail "VGA console of $conn:$n" $out }
    file delete -force $dir
}

proc act_details {} { foreach id [selected] { details $id } }
proc act_settings {} { foreach id [selected] { details $id settings } }

proc act_launch {} { go launch }

# Image aliases of the "images:" server known to conn's incus CLI, for the
# architecture of conn's host: the shortest alias of each image.  Cached per
# connection; empty if conn is offline or the list cannot be fetched.
proc image_aliases {conn} {
    if {[info exists ::images($conn)]} { return $::images($conn) }
    if {![.tree exists $conn] || [.tree set $conn status] ne "online"} { return {} }
    lassign [incus_json $conn query [ref $conn]:/1.0] ok server
    set filter [jget $server environment kernel_architecture]
    if {$filter ne ""} { set filter architecture=$filter }
    lassign [incus -t 5000 $conn image list images: {*}$filter --format json] ok out
    if {!$ok || [catch {json::json2dict $out} list]} { return {} }
    set aliases {}
    foreach image $list {
        set names [lmap a [jget $image aliases] {jget $a name}]
        if {![llength $names]} continue
        set shortest [lindex [lsort -integer -index 0 [lmap n $names {list [string length $n] $n}]] 0 1]
        lappend aliases images:$shortest
    }
    set ::images($conn) [lsort -unique -dictionary $aliases]
}

# Coroutine: the "New instance" dialog.  The image list comes from the
# selected connection (fetched the first time, so the dialog may take a
# moment); any other image can be typed in.
proc launch {} {
    set conns [.tree children {}]
    set conn [conn_of [lindex [.tree selection] 0]]
    if {$conn eq ""} { set conn [lindex $conns 0] }
    set op [incr ::seq]
    activity $op "loading the image list of $conn…"
    set images [image_aliases $conn]
    activity $op ""
    set f [form "New instance" [list \
        [list conn     Connection                         combo  $conn $conns] \
        [list project  "Project (empty = default)"        entry  ""] \
        [list name     "Name (empty = random)"            entry  ""] \
        [list image    Image                              ecombo "" $images] \
        [list vm       "Virtual machine"                  check  0] \
        [list cpu      "CPU limit"                        entry  ""] \
        [list mem      "Memory limit (e.g. 2GiB)"         entry  ""] \
        [list profiles "Profiles (empty = default)"       entry  ""] \
        [list start    "Start after creation"             check  1]]]
    if {$f eq "" || [dict get $f image] eq ""} return
    dict with f {}
    set argv [list [expr {$start ? "launch" : "init"}] $image [ref $conn]:$name]
    if {$project ne ""} { lappend argv --project $project }
    if {$vm}            { lappend argv --vm }
    if {$cpu ne ""}     { lappend argv -c limits.cpu=$cpu }
    if {$mem ne ""}     { lappend argv -c limits.memory=$mem }
    foreach prof $profiles { lappend argv -p $prof }
    act_run $conn "create $image on $conn" {*}$argv
}

proc act_add_host {} {
    set f [form "Add SSH host" {
        {name "Name"                                     entry ""}
        {dest "SSH destination (user@host or ssh alias)" entry ""}
        {sock "Incus socket on the host"                 entry /var/lib/incus/unix.socket}
    }]
    if {$f eq ""} return
    dict with f {}
    if {![regexp {^[A-Za-z0-9._-]+$} $name] || $dest eq "" || [.tree exists $name]} {
        fail "adding SSH host" "Need a new name (letters, digits, . _ -) and a destination."
        return
    }
    load_hosts
    dict set ::hosts $name [dict create dest $dest sock $sock]
    save_hosts
    refresh_all
}

proc act_remove_host {} {
    set conn [lindex [.tree selection] 0]
    if {![is_ssh $conn]} {
        fail "removing $conn" "Not an SSH host; incus remotes are removed with `incus remote remove`."
        return
    }
    if {![confirm "Remove SSH host $conn?" "It is removed from $::cfg(hostsfile)."]} return
    ssh_close $conn
    load_hosts
    dict unset ::hosts $conn
    save_hosts
    refresh_all
}

# ---------------------------------------------------- instance details window

# Settings page: config key (or description, profiles), label, field type.
set SETTINGS {
    limits.cpu      "CPU limit"     entry
    limits.memory   "Memory limit"  entry
    boot.autostart  Autostart       check
    description     Description     text
    profiles        Profiles        entry
}

# The details window of instance id: a toolbar with its actions, and a
# sidebar with the pages Info, Settings, Snapshots and YAML.
proc details {id {page info}} {
    if {[info exists ::win($id)] && [winfo exists $::win($id)]} {
        set w $::win($id)
        wm deiconify $w
        raise $w
        $w.side selection set $page
        return
    }
    set w [toplevel .d[incr ::seq]]
    set ::win($id) $w
    lassign [split $id /] conn p n
    wm title $w "$conn:$n  ($p)"
    wm geometry $w 900x560

    # toolbar, as in the main window
    ttk::frame $w.tb -padding 4
    foreach {text cmd} [list \u25b6\ Start    [list details_act $w $id start] \
                             \u2016\ Pause    [list details_act $w $id pause] \
                             \u25a0\ Stop     [list details_act $w $id stop] \
                             \u27f3\ Restart  [list details_act $w $id restart] \
                             "Force stop"     [list details_act $w $id stop --force] \
                             -                {} \
                             \u276f\ Shell    [list open_shell $id] \
                             \u25a3\ Console  [list open_console $id]] {
        if {$text eq "-"} {
            pack [ttk::separator $w.tb.s[incr ::seq] -orient vertical] -side left -fill y -padx 4
        } else {
            pack [ttk::button $w.tb.b[incr ::seq] -text $text -command $cmd -style Toolbutton] -side left
        }
    }

    # sidebar and pages, stacked in one grid cell
    ttk::treeview $w.side -show tree -selectmode browse
    $w.side column #0 -width 140
    ttk::frame $w.p
    foreach {name label} {info Info settings Settings yaml YAML snap Snapshots} {
        $w.side insert {} end -id $name -text $label
        grid [ttk::frame $w.p.$name] -row 0 -column 0 -sticky nsew
    }
    grid rowconfigure $w.p 0 -weight 1
    grid columnconfigure $w.p 0 -weight 1
    bind $w.side <<TreeviewSelect>> [list apply {{w} { raise $w.p.[$w.side selection] }} $w]

    textpane $w.p.info -state disabled

    set f $w.p.settings
    set row 0
    foreach {key label type} $::SETTINGS {
        set ::page($w,$key) ""
        set v $f.v[incr row]
        switch -- $type {
            entry { ttk::entry $v -textvariable ::page($w,$key) }
            check { ttk::checkbutton $v -variable ::page($w,$key) -onvalue true -offvalue false }
            text  { text $v -height 2 -wrap word -font TkTextFont; set ::page($w,text,$key) $v }
        }
        grid [ttk::label $f.l$row -text $label] $v \
             [ttk::label $f.h$row -textvariable ::page($w,hint,$key) -foreground gray40] \
             -sticky w -padx 4 -pady 4
        if {$type ne "check"} { grid configure $v -sticky ew }
    }
    grid columnconfigure $f 1 -weight 1
    grid [ttk::label $f.note -foreground gray40 -text "Empty fields are unset."] - - -sticky w -padx 4
    grid [buttons $f.b [list Apply [list go details_apply $w $id] \
                             Revert [list details_fill $w]]] - - -sticky w -pady 10

    set t [ttk::treeview $w.p.snap.t -columns {created stateful} -selectmode extended]
    $t heading #0 -text Name -anchor w
    $t heading created -text Created -anchor w
    $t heading stateful -text Stateful -anchor w
    buttons $w.p.snap.b [list Create… [list go snap_create $w $id] \
                              Restore… [list go snap_restore $w $id] \
                              Delete…  [list go snap_delete $w $id]]
    pack $w.p.snap.b -side bottom -anchor w -pady 4
    pack $t -fill both -expand 1

    textpane $w.p.yaml -undo 1
    bind $w.p.yaml.t <KeyRelease> [list highlight $w.p.yaml.t]
    bind $w.p.yaml.t <ButtonRelease> [list highlight $w.p.yaml.t]
    buttons $w.p.yaml.b [list Save [list go details_save $w $id] \
                              "Discard changes" [list details_reload $w $id 1]]
    grid $w.p.yaml.b - -sticky w -pady 4

    buttons $w.b [list Reload [list details_reload $w $id 1] \
                       Close  [list details_close $w $id]]

    pack $w.tb -fill x
    pack $w.b -side bottom -anchor e -padx 6 -pady 4
    pack $w.side -side left -fill y -padx {6 0} -pady 6
    pack $w.p -fill both -expand 1 -padx 6 -pady 6
    bind $w <Escape> [list details_close $w $id]
    wm protocol $w WM_DELETE_WINDOW [list details_close $w $id]
    $w.side selection set $page
    go details_load $w $id
}

# Text widget with scrollbars filling frame f, as $f.t.
proc textpane {f args} {
    text $f.t -font TkFixedFont -wrap none {*}$args \
        -yscrollcommand [list $f.y set] -xscrollcommand [list $f.x set]
    ttk::scrollbar $f.y -command [list $f.t yview]
    ttk::scrollbar $f.x -orient horizontal -command [list $f.t xview]
    grid $f.t $f.y -sticky nsew
    grid $f.x -sticky ew
    grid columnconfigure $f 0 -weight 1
    grid rowconfigure $f 0 -weight 1
}

# Frame f with a row of buttons from a {label command ...} list.
proc buttons {f spec} {
    ttk::frame $f
    foreach {label cmd} $spec {
        pack [ttk::button $f.b[incr ::seq] -text $label -command $cmd] -side left -padx 3
    }
    return $f
}

proc settext {t text} {
    set state [$t cget -state]
    $t configure -state normal
    $t delete 1.0 end
    $t insert end $text
    $t configure -state $state
}

proc yaml_modified {w} { $w.p.yaml.t edit modified }

proc details_close {w id} {
    if {[yaml_modified $w] && ![confirm "Discard unsaved YAML changes?" ""]} return
    unset -nocomplain ::win($id) ::loaded($w)
    array unset ::page $w,*
    destroy $w
}

proc details_reload {w id {force 0}} {
    if {$force && [yaml_modified $w] && ![confirm "Discard unsaved YAML changes?" ""]} return
    go details_load $w $id $force
}

# Coroutine: (re)load all pages.  Unsaved YAML edits are kept unless force.
# After every command the window may have been closed meanwhile.
proc details_load {w id {force 0}} {
    lassign [split $id /] conn p n
    lassign [incus_get $conn info {*}[target $id]] ok out
    if {![winfo exists $w]} return
    settext $w.p.info.t $out
    highlight $w.p.info.t

    lassign [incus_json $conn query "[ref $conn]:/1.0/instances/$n?project=$p"] ok d
    if {![winfo exists $w]} return
    if {$ok} {
        set ::loaded($w) [dict create description [jget $d description] \
                              profiles [join [jget $d profiles]]]
        foreach {key label type} $::SETTINGS {
            if {$key in {description profiles}} continue
            set eff [jget $d expanded_config $key]
            # a check box shows the effective value: "" means false
            dict set ::loaded($w) $key [expr {$type eq "check" ? ($eff eq "true" ? "true" : "false")
                                                               : [jget $d config $key]}]
            set ::page($w,hint,$key) [expr {[jget $d config $key] eq "" && $eff ne ""
                                            ? "from profile: $eff" : ""}]
        }
        details_fill $w
    }

    if {$force || ![yaml_modified $w]} {
        lassign [incus_get $conn config show {*}[target $id]] ok out
        if {![winfo exists $w]} return
        settext $w.p.yaml.t $out
        $w.p.yaml.t edit reset
        $w.p.yaml.t edit modified 0
    }
    highlight $w.p.yaml.t

    lassign [incus_json $conn snapshot list {*}[target $id] --format json] ok snaps
    if {![winfo exists $w]} return
    set t $w.p.snap.t
    $t delete [$t children {}]
    if {$ok} {
        set rows [lmap s $snaps {list [jget $s created_at] [jget $s name] [jget $s stateful]}]
        foreach row [lsort -index 0 $rows] {
            lassign $row created name stateful
            regsub {^(.{10})T(.{8}).*} $created {\1 \2 UTC} created
            $t insert {} end -id $name -text $name -values [list $created $stateful]
        }
        $w.side item snap -text "Snapshots ([llength $snaps])"
    }
}

# Settings page: show the values last loaded (also Revert).
proc details_fill {w} {
    if {![info exists ::loaded($w)]} return
    dict for {key value} $::loaded($w) { field $w $key $value }
}

# Get, or set to value, a field of the Settings page of window w.
proc field {w key args} {
    if {[info exists ::page($w,text,$key)]} {
        if {[llength $args]} { settext $::page($w,text,$key) [lindex $args 0] }
        return [$::page($w,text,$key) get 1.0 end-1c]
    }
    set ::page($w,$key) {*}$args
}

# Colour keys, quoted strings and comments in text widget t: YAML, and the
# similar output of incus info.
proc highlight {t} {
    foreach {tag colour re} {
        key     #1a5fb4 {^\s*(- )?[^:#\n]+:(?=\s|$)}
        string  #26a269 {"[^"\n]*"|'[^'\n]*'}
        comment #77767b {(^|\s)#.*}
    } {
        $t tag configure $tag -foreground $colour
        $t tag remove $tag 1.0 end
        set lengths {}
        set starts [$t search -all -regexp -count lengths $re 1.0 end]
        foreach start $starts length $lengths {
            $t tag add $tag $start "$start + $length chars"
        }
    }
}

# Coroutine: apply the changed settings, stopping at the first failure; then
# the page is not reloaded, so that the values can be corrected.
proc details_apply {w id} {
    set cmds {}
    foreach {key label type} $::SETTINGS {
        set value [string trim [field $w $key]]
        if {$value eq [dict get $::loaded($w) $key]} continue
        switch -- $key {
            description { lappend cmds [list config set {*}[target $id] description=$value --property] }
            profiles    { lappend cmds [list profile assign {*}[target $id] [join $value ,]] }
            default {
                lappend cmds [expr {$value eq "" ? [list config unset {*}[target $id] $key]
                                                 : [list config set {*}[target $id] $key=$value]}]
            }
        }
    }
    foreach argv $cmds {
        if {![act_run [conn_of $id] "update $id" {*}$argv]} return
    }
    if {[winfo exists $w]} { details_load $w $id }
}

# Action from the window's toolbar: run it, then reload the window.
proc details_act {w id verb args} {
    go details_do $w $id "$verb $id" [list [list $verb {*}[target $id] {*}$args]]
}

# Coroutine: run incus commands for the window, stop at the first failure,
# then reload it.
proc details_do {w id what cmds} {
    foreach argv $cmds {
        if {![act_run [conn_of $id] $what {*}$argv]} break
    }
    if {[winfo exists $w]} { details_load $w $id }
}

proc details_save {w id} {
    set yaml [$w.p.yaml.t get 1.0 end-1c]
    lassign [incus -in $yaml [conn_of $id] config edit {*}[target $id]] ok out
    if {!$ok} { fail "saving YAML of $id (your edits are kept)" $out; return }
    log "ok: config edit $id"
    refresh [conn_of $id]
    if {![winfo exists $w]} return
    $w.p.yaml.t edit modified 0
    details_load $w $id
}

proc snap_create {w id} {
    set f [form "Create snapshot" {
        {name     "Name (empty = auto)"       entry ""}
        {stateful "Stateful (include memory)" check 0}
    } $w]
    if {$f eq ""} return
    set argv [list snapshot create {*}[target $id] {*}[dict get $f name]]
    if {[dict get $f stateful]} { lappend argv --stateful }
    details_do $w $id "snapshot $id" [list $argv]
}

proc snap_restore {w id} {
    set snap [lindex [$w.p.snap.t selection] 0]
    if {$snap eq "" || ![confirm "Restore $id to snapshot \"$snap\"?" \
                             "The current state of the instance is lost."]} return
    details_do $w $id "restore $id/$snap" [list [list snapshot restore {*}[target $id] $snap]]
}

proc snap_delete {w id} {
    set snaps [$w.p.snap.t selection]
    if {![llength $snaps] || ![confirm "Delete [llength $snaps] snapshot(s) of $id?" \
                                  [join $snaps \n]]} return
    details_do $w $id "delete snapshot of $id" \
        [lmap s $snaps {list snapshot delete {*}[target $id] $s}]
}

# --------------------------------------------------------------- form dialog

# Modal form.  fields: list of {key label type default ?values?}, with type
# entry | combo (read-only) | ecombo (editable) | check.
# Returns a dict key -> value, or "" if cancelled.
proc form {title fields {parent .}} {
    set w [toplevel .form[incr ::seq]]
    wm title $w $title
    wm transient $w $parent
    set f [ttk::frame $w.f -padding 12]
    pack $f -fill both -expand 1
    set row 0
    foreach field $fields {
        lassign $field key label type default values
        set var ::form($w,$key)
        set $var $default
        set e $f.e[incr row]
        switch -- $type {
            entry  { ttk::entry $e -textvariable $var -width 36 }
            combo  { ttk::combobox $e -textvariable $var -values $values -state readonly }
            ecombo { ttk::combobox $e -textvariable $var -values $values }
            check  { ttk::checkbutton $e -variable $var }
        }
        grid [ttk::label $f.l$row -text $label] $e -sticky w -padx 4 -pady 3
        if {$type ne "check"} { grid configure $e -sticky ew }
    }
    grid columnconfigure $f 1 -weight 1
    grid [buttons $f.b [list OK [list set ::form($w,done) 1] \
                             Cancel [list set ::form($w,done) 0]]] - -sticky e -pady {10 0}
    bind $w <Return> [list set ::form($w,done) 1]
    bind $w <Escape> [list set ::form($w,done) 0]
    wm protocol $w WM_DELETE_WINDOW [list set ::form($w,done) 0]
    tkwait visibility $w
    catch {grab $w}
    focus $f.e1
    # The form may already be answered (e.g. by a test) before we get here.
    if {![info exists ::form($w,done)]} { vwait ::form($w,done) }

    set result ""
    if {$::form($w,done)} {
        foreach field $fields {
            set key [lindex $field 0]
            dict set result $key [string trim $::form($w,$key)]
        }
    }
    destroy $w
    array unset ::form $w,*
    return $result
}

# ---------------------------------------------------------------------- main

# Quit, closing the shared ssh connections (VGA forwards use them too).
proc quit {} {
    foreach conn [dict keys $::hosts] { ssh_close $conn }
    exit
}

# Preferences file: one "key value" per line, in Tcl list syntax.  Read as
# data, never executed; unknown keys are ignored.
proc load_prefs {} {
    if {[catch {open $::cfg(conffile)} f]} return
    catch {
        dict for {key value} [read $f] {
            if {$key in $::PREFS} { set ::cfg($key) $value }
        }
    }
    close $f
}

proc save_prefs {} {
    file mkdir [file dirname $::cfg(conffile)]
    set f [open $::cfg(conffile) w]
    foreach key $::PREFS { puts $f [list $key $::cfg($key)] }
    close $f
}

proc act_preferences {} {
    set f [form Preferences [list \
        [list term        "Terminal (command, e.g. xterm -e)" entry $::cfg(term)] \
        [list incus       "Incus command"                     entry $::cfg(incus)] \
        [list ssh         "SSH command"                       entry $::cfg(ssh)] \
        [list interval    "Auto-refresh (seconds, 0 = off)"   combo $::cfg(interval) {0 10 30 60}] \
        [list allprojects "All projects"                      check $::cfg(allprojects)] \
        [list showlog     "Show log"                          check $::cfg(showlog)]]]
    if {$f eq ""} return
    dict for {key value} $f { set ::cfg($key) $value }
    save_prefs
    show_log
    refresh_all
}

proc main {} {
    file mkdir $::cfg(rundir)
    file attributes $::cfg(rundir) -permissions 0700
    load_prefs
    build
    show_log
    set_icon
    refresh_all
    after [expr {max(5, $::cfg(interval)) * 1000}] autorefresh
}

if {![info exists ::tkincus_nomain]} { main }
