#!/usr/bin/env wish
# tkincus — a minimal virt-manager-like GUI for several (non-clustered)
# Incus remotes.  It drives the `incus` CLI, so remotes, certificates and
# projects come from the normal client config (~/.config/incus).
#
# Environment:
#   TKINCUS_INCUS  command prefix used to call incus      (default: incus)
#                  e.g. "sudo -n incus"
#   TKINCUS_TERM   terminal command prefix for shell/console; the incus
#                  argv is appended (default: auto-detect), e.g. "foot"
#                  or "xterm -e"

package require Tk 8.6
package require json

namespace eval cfg {
    variable incus    [expr {[info exists ::env(TKINCUS_INCUS)] ? $::env(TKINCUS_INCUS) : "incus"}]
    variable term     [expr {[info exists ::env(TKINCUS_TERM)]  ? $::env(TKINCUS_TERM)  : ""}]
    variable timeout  20000     ;# ms, for read-only queries
    variable interval 10        ;# auto refresh in seconds, 0 = off
    variable allprojects 0
    variable images {
        images:debian/13 images:debian/12 images:ubuntu/24.04
        images:alpine/3.22 images:fedora/42 images:archlinux
    }
}

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

# Safe nested dict get: returns "" for missing keys and JSON null.
proc dg {d args} {
    if {[catch {dict get $d {*}$args} v] || $v eq "null"} { return "" }
    return $v
}

proc human {b} {
    if {$b eq "" || ![string is wide -strict $b]} { return $b }
    set units {B KiB MiB GiB TiB PiB}
    set v [expr {double($b)}]
    set i 0
    while {$v >= 1024 && $i < [llength $units] - 1} {
        set v [expr {$v / 1024}]
        incr i
    }
    if {$i == 0} { return "$b B" }
    return [format "%.1f %s" $v [lindex $units $i]]
}

proc firstline {s} { return [lindex [split [string trim $s] \n] 0] }

proc log {msg} {
    set line "[clock format [clock seconds] -format %H:%M:%S]  $msg"
    if {[winfo exists .pw.log.t]} {
        .pw.log.t configure -state normal
        .pw.log.t insert end $line\n
        # keep the log bounded
        if {[.pw.log.t count -lines 1.0 end] > 1000} {
            .pw.log.t delete 1.0 200.0
        }
        .pw.log.t see end
        .pw.log.t configure -state disabled
    } else {
        puts stderr $line
    }
}

# ---------------------------------------------------------------------------
# Asynchronous incus runner
# ---------------------------------------------------------------------------

namespace eval incus {
    variable seq 0
    variable jobs
    variable pending 0
}

# Run `incus {*}$argv` without blocking the GUI.  When finished, calls
#   {*}$cb ok stdout stderr
# timeout (ms) kills the process; 0 = no timeout.  stdin is fed if non-empty.
proc incus::run {argv cb {timeout 0} {stdin ""}} {
    variable seq
    variable jobs
    variable pending
    set id [incr seq]
    ::log "\$ incus [join $argv]"

    lassign [chan pipe] er ew
    set cmd [list {*}$::cfg::incus {*}$argv 2>@ $ew]
    if {$stdin ne ""} {
        lappend cmd << $stdin
    } else {
        lappend cmd < /dev/null
    }
    if {[catch {open |$cmd r} fh]} {
        close $er
        close $ew
        after idle [list {*}$cb 0 "" $fh]
        return
    }
    close $ew
    foreach c [list $fh $er] {
        fconfigure $c -blocking 0 -encoding utf-8 -translation auto
    }
    set jobs($id) [dict create fh $fh er $er out "" err "" cb $cb \
                       outeof 0 erreof 0 timer "" timedout 0 tmo $timeout]
    fileevent $fh readable [list incus::_read $id fh out outeof]
    fileevent $er readable [list incus::_read $id er err erreof]
    if {$timeout > 0} {
        dict set jobs($id) timer [after $timeout [list incus::_timeout $id]]
    }
    incr pending
    ::ui::status
    return $id
}

# Run several argvs one after the other, stopping at the first failure.
# cb gets the result of the last command run.
proc incus::chain {argvs cb} {
    if {![llength $argvs]} {
        after idle [list {*}$cb 1 "" ""]
        return
    }
    run [lindex $argvs 0] [list incus::_chain_next [lrange $argvs 1 end] $cb]
}

proc incus::_chain_next {rest cb ok out err} {
    if {!$ok || ![llength $rest]} {
        {*}$cb $ok $out $err
        return
    }
    chain $rest $cb
}

proc incus::_read {id chankey bufkey eofkey} {
    variable jobs
    if {![info exists jobs($id)]} return
    set c [dict get $jobs($id) $chankey]
    dict append jobs($id) $bufkey [read $c]
    if {[eof $c]} {
        fileevent $c readable {}
        dict set jobs($id) $eofkey 1
        if {[dict get $jobs($id) outeof] && [dict get $jobs($id) erreof]} {
            _finish $id
        }
    }
}

proc incus::_timeout {id} {
    variable jobs
    if {![info exists jobs($id)]} return
    dict set jobs($id) timedout 1
    catch {exec kill {*}[pid [dict get $jobs($id) fh]]}
}

proc incus::_finish {id} {
    variable jobs
    variable pending
    set j $jobs($id)
    unset jobs($id)
    after cancel [dict get $j timer]
    set fh [dict get $j fh]
    fconfigure $fh -blocking 1
    set ok [expr {![catch {close $fh} msg]}]
    close [dict get $j er]
    set err [string trim [dict get $j err]]
    if {[dict get $j timedout]} {
        set ok 0
        set err "timeout after [expr {[dict get $j tmo] / 1000}] s\n$err"
    } elseif {!$ok && $err eq ""} {
        set err $msg
    }
    incr pending -1
    ::ui::status
    if {[catch {{*}[dict get $j cb] $ok [dict get $j out] $err} e]} {
        ::log "internal error: $e"
        puts stderr $::errorInfo
    }
}

# ---------------------------------------------------------------------------
# Model: remotes and instances
# ---------------------------------------------------------------------------

namespace eval model {
    variable remotes [dict create]  ;# name -> remote config (incus protocol only)
    variable busy                   ;# array remote -> 1 while listing
    variable again                  ;# array remote -> 1 if refresh requested while busy
    variable server                 ;# array remote -> "incus X.Y" once known
    variable lastrefresh ""
}

proc model::load_remotes {} {
    variable remotes
    if {[catch {exec {*}$::cfg::incus remote list --format json < /dev/null} out]} {
        ::log "remote list failed: [firstline $out]"
        return
    }
    set all [json::json2dict $out]
    set remotes [dict create]
    foreach name [lsort -dictionary [dict keys $all]] {
        set r [dict get $all $name]
        if {[dg $r Protocol] eq "incus"} {
            dict set remotes $name $r
        }
    }
    ::ui::sync_remotes
}

proc model::refresh_all {} {
    variable remotes
    variable lastrefresh
    load_remotes
    foreach r [dict keys $remotes] { refresh $r }
    set lastrefresh [clock format [clock seconds] -format %H:%M:%S]
}

proc model::refresh {r} {
    variable busy
    variable again
    variable server
    if {[info exists busy($r)]} {
        set again($r) 1
        return
    }
    set busy($r) 1
    set argv [list list $r: --format json]
    if {$::cfg::allprojects} { lappend argv --all-projects }
    incus::run $argv [list model::on_list $r] $::cfg::timeout
    incus::run [list query $r:/1.0/resources] [list model::on_resources $r] $::cfg::timeout
    if {![info exists server($r)]} {
        incus::run [list query $r:/1.0] [list model::on_server $r] $::cfg::timeout
    }
}

proc model::on_list {r ok out err} {
    variable busy
    variable again
    unset -nocomplain busy($r)
    if {!$ok} {
        ::ui::remote_error $r [firstline $err]
    } elseif {[catch {json::json2dict $out} list]} {
        ::ui::remote_error $r "bad JSON: $list"
    } else {
        set rows {}
        foreach inst $list { lappend rows [inst_row $inst] }
        ::ui::set_instances $r $rows
    }
    if {[info exists again($r)]} {
        unset again($r)
        refresh $r
    }
}

proc model::on_resources {r ok out err} {
    if {!$ok || [catch {json::json2dict $out} d]} return
    set total [dg $d memory total]
    set used  [dg $d memory used]
    set mem ""
    if {$total ne ""} { set mem "[human $used] / [human $total]" }
    set cpus [dg $d cpu total]
    ::ui::set_remote_resources $r $mem [expr {$cpus ne "" ? "$cpus cores" : ""}]
}

proc model::on_server {r ok out err} {
    variable server
    if {!$ok || [catch {json::json2dict $out} d]} return
    set server($r) "incus [dg $d environment server_version]"
    if {[dg $d environment server_clustered] eq "true"} {
        append server($r) " (cluster)"
    }
    ::ui::set_remote_server $r $server($r)
}

# Reduce an instance JSON object to the fields shown in the tree.
proc model::inst_row {inst} {
    set status [dg $inst status]
    set type   [expr {[dg $inst type] eq "virtual-machine" ? "VM" : "CT"}]
    set ips {}
    set net [dg $inst state network]
    if {$net ne ""} {
        foreach ifname [lsort -dictionary [dict keys $net]] {
            set iface [dict get $net $ifname]
            if {$ifname eq "lo" || [dg $iface type] eq "loopback"} continue
            foreach a [dg $iface addresses] {
                if {[dg $a family] eq "inet" && [dg $a scope] eq "global"} {
                    lappend ips [dg $a address]
                }
            }
        }
    }
    set used  [dg $inst state memory usage]
    set limit [dg $inst expanded_config limits.memory]
    if {$status eq "Running" && $used ne "" && $used > 0} {
        set mem [human $used]
    } else {
        set mem "—"
    }
    if {$limit ne ""} { append mem " / $limit" }
    set cpu [dg $inst expanded_config limits.cpu]
    if {$cpu eq ""} { set cpu "—" }
    set snaps [llength [dg $inst snapshots]]
    return [dict create name [dg $inst name] project [dg $inst project] \
                status $status type $type ipv4 [join $ips ", "] \
                mem $mem cpu $cpu snaps $snaps]
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

namespace eval act {}

# Target argument list for an instance key {remote project name}.
proc act::target {key} {
    lassign $key r p n
    return [list $r:$n --project $p]
}

proc act::done {remotes what ok out err} {
    if {$ok} {
        ::log "ok: $what"
    } else {
        ::log "FAILED: $what: [firstline $err]"
        tk_messageBox -parent . -icon error -title tkincus \
            -message "$what failed" -detail $err
    }
    foreach r $remotes { model::refresh $r }
}

# Simple verb applied to every selected instance: start, stop, restart, ...
proc act::simple {verb args} {
    foreach key [ui::selected_instances] {
        lassign $key r p n
        incus::run [list $verb {*}[target $key] {*}$args] \
            [list act::done [list $r] "$verb $r:$n"]
    }
}

proc act::delete {} {
    set keys [ui::selected_instances]
    if {![llength $keys]} return
    set names [lmap k $keys { lassign $k r p n; string cat $r:$n }]
    set ans [tk_messageBox -parent . -icon warning -type yesno -default no \
                 -title "Delete instances" \
                 -message "Delete [llength $keys] instance(s)?" \
                 -detail "[join $names \n]\n\nRunning instances are force-stopped. This cannot be undone."]
    if {$ans ne "yes"} return
    foreach key $keys {
        lassign $key r p n
        incus::run [list delete --force {*}[target $key]] \
            [list act::done [list $r] "delete $r:$n"]
    }
}

proc act::snapshot {} {
    set keys [ui::selected_instances]
    if {![llength $keys]} return
    set f [ui::form "Create snapshot" {
        {name "Snapshot name (empty = auto)" entry ""}
        {stateful "Stateful (include memory)" check 0}
    }]
    if {$f eq ""} return
    foreach key $keys {
        lassign $key r p n
        set argv [list snapshot create {*}[target $key]]
        if {[dict get $f name] ne ""} { lappend argv [dict get $f name] }
        if {[dict get $f stateful]} { lappend argv --stateful }
        incus::run $argv [list act::done [list $r] "snapshot $r:$n"]
    }
}

proc act::copymove {} {
    set keys [ui::selected_instances]
    if {[llength $keys] != 1} {
        tk_messageBox -parent . -icon info -title tkincus \
            -message "Select exactly one instance to copy or move."
        return
    }
    lassign [lindex $keys 0] r p n
    set f [ui::form "Copy / move $r:$n" [list \
        [list mode "Operation" combo copy {copy move}] \
        [list dest "Destination remote" combo $r [dict keys $model::remotes]] \
        [list name "Destination name" entry $n] \
        [list tproject "Target project (empty = same)" entry ""] \
        [list instonly "Without snapshots" check 0] \
    ]]
    if {$f eq ""} return
    dict with f {}
    if {$name eq ""} { set name $n }
    if {$dest eq $r && $name eq $n && $tproject eq ""} {
        tk_messageBox -parent . -icon info -title tkincus \
            -message "Source and destination are the same."
        return
    }
    set argv [list $mode $r:$n $dest:$name --project $p]
    if {$tproject ne ""} { lappend argv --target-project $tproject }
    if {$instonly} { lappend argv --instance-only }
    incus::run $argv [list act::done [list $r $dest] "$mode $r:$n -> $dest:$name"]
}

proc act::launch {} {
    set remotes [dict keys $model::remotes]
    if {![llength $remotes]} return
    set r [ui::selected_remote]
    if {$r eq ""} { set r [lindex $remotes 0] }
    set f [ui::form "New instance" [list \
        [list remote "Remote" combo $r $remotes] \
        [list project "Project (empty = remote default)" entry ""] \
        [list name "Name (empty = random)" entry ""] \
        [list image "Image" ecombo [lindex $::cfg::images 0] $::cfg::images] \
        [list vm "Virtual machine" check 0] \
        [list cpu "CPU limit (limits.cpu)" entry ""] \
        [list mem "Memory limit (limits.memory, e.g. 2GiB)" entry ""] \
        [list profiles "Profiles (space separated, empty = default)" entry ""] \
        [list start "Start after creation" check 1] \
    ]]
    if {$f eq ""} return
    dict with f {}
    if {$image eq ""} return
    set argv [list [expr {$start ? "launch" : "init"}] $image $remote:$name]
    if {$project ne ""} { lappend argv --project $project }
    if {$vm} { lappend argv --vm }
    if {$cpu ne ""} { lappend argv -c limits.cpu=$cpu }
    if {$mem ne ""} { lappend argv -c limits.memory=$mem }
    foreach prof $profiles { lappend argv -p $prof }
    incus::run $argv [list act::done [list $remote] "create on $remote ($image)"]
}

# Open a terminal emulator running argv.
proc act::in_terminal {argv} {
    set t $::cfg::term
    if {$t ne ""} {
        set cmd [list {*}$t {*}$argv]
    } else {
        set t ""
        foreach c {x-terminal-emulator foot kitty alacritty wezterm konsole
                   gnome-terminal xfce4-terminal xterm} {
            if {[auto_execok $c] ne ""} { set t $c; break }
        }
        if {$t eq ""} {
            tk_messageBox -parent . -icon error -title tkincus \
                -message "No terminal emulator found." -detail "Set TKINCUS_TERM."
            return
        }
        switch -- $t {
            gnome-terminal  { set cmd [list $t -- {*}$argv] }
            kitty - foot    { set cmd [list $t {*}$argv] }
            wezterm         { set cmd [list $t start -- {*}$argv] }
            xfce4-terminal  { set cmd [list $t -x {*}$argv] }
            default         { set cmd [list $t -e {*}$argv] }
        }
    }
    ::log "\$ [join $cmd]"
    if {[catch {exec {*}$cmd < /dev/null >& /dev/null &} e]} {
        tk_messageBox -parent . -icon error -title tkincus -message $e
    }
}

proc act::shell {} {
    set sh {if command -v bash >/dev/null 2>&1; then exec bash -l; else exec sh -l; fi}
    foreach key [ui::selected_instances] {
        in_terminal [list {*}$::cfg::incus exec {*}[target $key] -- sh -c $sh]
    }
}

proc act::console {} {
    foreach key [ui::selected_instances] {
        in_terminal [list {*}$::cfg::incus console {*}[target $key]]
    }
}

proc act::vga {} {
    foreach key [ui::selected_instances] {
        if {[ui::inst_field $key type] ne "VM"} continue
        set cmd [list {*}$::cfg::incus console {*}[target $key] --type=vga]
        ::log "\$ [join $cmd]"
        if {[catch {exec {*}$cmd < /dev/null >& /dev/null &} e]} {
            tk_messageBox -parent . -icon error -title tkincus -message $e
        }
    }
}

# Open the details/editor window for every selected instance.
proc act::details {{tab base}} {
    foreach key [ui::selected_instances] { ed::open $key $tab }
}

# ---------------------------------------------------------------------------
# Instance details / editor window: Info, Base, YAML and Snapshots tabs
# ---------------------------------------------------------------------------

namespace eval ed {
    variable win    ;# array key -> toplevel
    variable st     ;# array "$w,field" -> per-window state
    # Base-tab fields backed by instance config keys.
    variable cfgfields {cpu limits.cpu mem limits.memory autostart boot.autostart}
}

proc ed::open {key {tab base}} {
    variable win
    variable st
    if {[info exists win($key)] && [winfo exists $win($key)]} {
        set w $win($key)
        wm deiconify $w
        raise $w
        $w.nb select $w.nb.$tab
        return
    }
    lassign $key r p n
    set w .ed[incr ::ui::seq]
    set win($key) $w
    set st($w,key) $key
    set st($w,status) ""
    set st($w,orig) {}
    toplevel $w
    wm title $w "$r:$n  ($p)"
    wm geometry $w 820x560

    ttk::notebook $w.nb
    ttk::frame $w.bot -padding {8 4}
    ttk::label $w.bot.status -textvariable ed::st($w,status) -anchor w
    ttk::button $w.bot.reload -text "Reload" -command [list ed::reload $w]
    ttk::button $w.bot.close -text "Close" -command [list ed::close $w]
    pack $w.bot.close $w.bot.reload -side right -padx 2
    pack $w.bot.status -side left -fill x -expand 1
    pack $w.bot -side bottom -fill x
    pack $w.nb -fill both -expand 1 -padx 6 -pady 6

    # --- Info
    set f [ttk::frame $w.nb.info]
    scrolled_text $f -state disabled
    $w.nb add $f -text Info

    # --- Base
    set f [ttk::frame $w.nb.base -padding 12]
    set row 0
    foreach {field label hint} {
        desc      Description              ""
        cpu       "CPU limit"             "limits.cpu — e.g. 2 or 0-3"
        mem       "Memory limit"          "limits.memory — e.g. 2GiB or 50%"
        autostart "Autostart"             "boot.autostart"
        profiles  "Profiles"              "space separated, applied in order"
    } {
        set st($w,$field) ""
        set st($w,eff_$field) ""
        ttk::label $f.l$field -text $label
        if {$field eq "autostart"} {
            ttk::combobox $f.e$field -textvariable ed::st($w,$field) \
                -values {(unset) true false} -state readonly -width 10
        } else {
            ttk::entry $f.e$field -textvariable ed::st($w,$field) -width 40
        }
        ttk::label $f.h$field -text $hint -foreground gray40
        ttk::label $f.x$field -textvariable ed::st($w,eff_$field) -foreground steelblue
        grid $f.l$field $f.e$field $f.h$field -sticky w -padx 4 -pady {6 0}
        grid x $f.x$field - -sticky w -padx 4
        if {$field ne "autostart"} { grid configure $f.e$field -sticky ew }
        incr row
    }
    grid columnconfigure $f 1 -weight 1
    ttk::label $f.note -foreground gray40 -wraplength 560 -justify left -text \
        "Empty fields unset the key on the instance, so the value from the profiles applies. Some changes (e.g. memory on a running VM) may need a restart."
    set b [ttk::frame $f.buttons]
    ttk::button $b.apply -text Apply -command [list ed::apply_base $w]
    ttk::button $b.revert -text Revert -command [list ed::fill_base $w]
    pack $b.apply $b.revert -side left -padx 4
    grid $f.note - - -sticky w -pady {16 4}
    grid $b - - -sticky w -pady 8
    $w.nb add $f -text Base

    # --- YAML
    set f [ttk::frame $w.nb.yaml]
    scrolled_text $f -undo 1
    set b [ttk::frame $f.buttons -padding {0 4}]
    ttk::button $b.save -text "Save" -command [list ed::save_yaml $w]
    ttk::button $b.load -text "Discard changes" -command [list ed::reload $w yaml 1]
    ttk::label $b.hint -foreground gray40 \
        -text "incus config show / incus config edit (instance-local config, not expanded)"
    pack $b.save $b.load -side left -padx 4
    pack $b.hint -side left -padx 12
    grid $b - -sticky ew
    $w.nb add $f -text YAML

    # --- Snapshots
    set f [ttk::frame $w.nb.snap]
    ttk::treeview $f.tree -columns {created stateful expires} -selectmode extended \
        -yscrollcommand [list $f.y set]
    ttk::scrollbar $f.y -command [list $f.tree yview]
    foreach {c txt wd} {#0 Name 200 created Created 200 stateful Stateful 80 expires Expires 200} {
        $f.tree heading $c -text $txt -anchor w
        $f.tree column $c -width $wd -anchor w
    }
    set b [ttk::frame $f.buttons -padding {0 4}]
    foreach {name txt} {create Create… restore Restore… rename Rename… delete Delete…} {
        ttk::button $b.$name -text $txt -command [list ed::snap_$name $w]
        pack $b.$name -side left -padx 4
    }
    grid $f.tree $f.y -sticky nsew
    grid $b - -sticky ew
    grid columnconfigure $f 0 -weight 1
    grid rowconfigure $f 0 -weight 1
    bind $f.tree <Delete> [list ed::snap_delete $w]
    $w.nb add $f -text Snapshots

    bind $w <Escape> [list ed::close $w]
    wm protocol $w WM_DELETE_WINDOW [list ed::close $w]
    $w.nb select $w.nb.$tab
    reload $w
}

# Text widget + scrollbars filling frame f (text is $f.t).
proc ed::scrolled_text {f args} {
    text $f.t -font TkFixedFont -wrap none {*}$args \
        -yscrollcommand [list $f.y set] -xscrollcommand [list $f.x set]
    ttk::scrollbar $f.y -command [list $f.t yview]
    ttk::scrollbar $f.x -orient horizontal -command [list $f.t xview]
    grid $f.t $f.y -sticky nsew
    grid $f.x -sticky ew
    grid columnconfigure $f 0 -weight 1
    grid rowconfigure $f 0 -weight 1
}

proc ed::close {w} {
    variable win
    variable st
    if {![winfo exists $w]} return
    if {[$w.nb.yaml.t edit modified]} {
        set ans [tk_messageBox -parent $w -icon question -type yesno -default no \
                     -title tkincus -message "Discard unsaved YAML changes?"]
        if {$ans ne "yes"} return
    }
    unset -nocomplain win($st($w,key))
    array unset st $w,*
    destroy $w
}

proc ed::setstatus {w msg} {
    variable st
    if {[winfo exists $w]} { set st($w,status) $msg }
}

# Reload the given parts.  The YAML editor keeps unsaved edits unless force.
proc ed::reload {w {parts {info base yaml snap}} {force 0}} {
    variable st
    if {![winfo exists $w]} return
    set key $st($w,key)
    lassign $key r p n
    set tgt [act::target $key]
    if {"info" in $parts} {
        incus::run [list info {*}$tgt] [list ed::on_info $w] $::cfg::timeout
    }
    if {"base" in $parts} {
        incus::run [list query "$r:/1.0/instances/$n?project=$p"] \
            [list ed::on_base $w] $::cfg::timeout
    }
    if {"yaml" in $parts} {
        if {$force && [$w.nb.yaml.t edit modified]} {
            set ans [tk_messageBox -parent $w -icon question -type yesno -default no \
                         -title tkincus -message "Discard unsaved YAML changes?"]
            if {$ans ne "yes"} { set parts [lsearch -all -inline -not $parts yaml] }
        }
        if {"yaml" in $parts} {
            if {!$force && [$w.nb.yaml.t edit modified]} {
                setstatus $w "YAML has unsaved changes; not reloaded."
            } else {
                incus::run [list config show {*}$tgt] [list ed::on_yaml $w] $::cfg::timeout
            }
        }
    }
    if {"snap" in $parts} {
        incus::run [list snapshot list {*}$tgt --format json] \
            [list ed::on_snap $w] $::cfg::timeout
    }
}

proc ed::on_info {w ok out err} {
    if {![winfo exists $w]} return
    set t $w.nb.info.t
    $t configure -state normal
    $t delete 1.0 end
    $t insert end [expr {$ok ? $out : "ERROR:\n$err"}]
    $t configure -state disabled
}

proc ed::on_base {w ok out err} {
    variable st
    variable cfgfields
    if {![winfo exists $w]} return
    if {!$ok || [catch {json::json2dict $out} d]} {
        setstatus $w "Loading config failed: [firstline $err]"
        return
    }
    set o [dict create desc [dg $d description] profiles [join [dg $d profiles]]]
    foreach {field cfgkey} $cfgfields {
        dict set o $field [dg $d config $cfgkey]
        set eff [dg $d expanded_config $cfgkey]
        set st($w,eff_$field) [expr {$eff ne "" && $eff ne [dict get $o $field]
                                     ? "effective: $eff (from profile)" : ""}]
    }
    set st($w,orig) $o
    fill_base $w
}

# Copy the loaded values into the Base form (also used by Revert).
proc ed::fill_base {w} {
    variable st
    dict for {field v} $st($w,orig) {
        if {$field eq "autostart" && $v eq ""} { set v (unset) }
        set st($w,$field) $v
    }
}

proc ed::on_yaml {w ok out err} {
    if {![winfo exists $w]} return
    set t $w.nb.yaml.t
    $t delete 1.0 end
    $t insert end [expr {$ok ? $out : "# ERROR: $err"}]
    $t edit reset
    $t edit modified 0
}

proc ed::on_snap {w ok out err} {
    if {![winfo exists $w]} return
    set t $w.nb.snap.tree
    $t delete [$t children {}]
    if {!$ok || [catch {json::json2dict $out} list]} {
        setstatus $w "Loading snapshots failed: [firstline $err]"
        return
    }
    foreach s [lsort -command {apply {{a b} {
        string compare [dict get $a created_at] [dict get $b created_at]}}} $list] {
        set exp [dg $s expires_at]
        if {$exp eq "" || [string match 0001-* $exp]} { set exp never }
        $t insert {} end -id [dg $s name] -text [dg $s name] -values [list \
            [ed::fmt_time [dg $s created_at]] \
            [expr {[dg $s stateful] eq "true" ? "yes" : "no"}] \
            [ed::fmt_time $exp]]
    }
    $w.nb tab $w.nb.snap -text "Snapshots ([llength $list])"
}

# "2026-11-29T10:59:03.55Z" -> "2026-11-29 10:59:03 UTC"
proc ed::fmt_time {s} {
    if {[regexp {^(\d{4}-\d\d-\d\d)T(\d\d:\d\d:\d\d)} $s -> d t]} {
        return "$d $t UTC"
    }
    return $s
}

# Run a sequence of incus commands; afterwards reload the window and the tree.
proc ed::exec_chain {w what argvs {parts {info base yaml snap}}} {
    variable st
    if {![llength $argvs]} {
        setstatus $w "Nothing to change."
        return
    }
    setstatus $w "$what…"
    incus::chain $argvs [list ed::chain_done $w $st($w,key) $what $parts]
}

proc ed::chain_done {w key what parts ok out err} {
    if {$ok} {
        ::log "ok: $what"
        setstatus $w "$what: done."
    } else {
        ::log "FAILED: $what: [firstline $err]"
        setstatus $w "$what: FAILED."
        tk_messageBox -parent [expr {[winfo exists $w] ? $w : "."}] -icon error \
            -title tkincus -message "$what failed" -detail $err
    }
    reload $w $parts
    model::refresh [lindex $key 0]
}

proc ed::apply_base {w} {
    variable st
    variable cfgfields
    set key $st($w,key)
    lassign $key r p n
    set tgt [act::target $key]
    set o $st($w,orig)
    if {$o eq ""} return
    set cmds {}
    set sets {}
    foreach {field cfgkey} $cfgfields {
        set new [string trim $st($w,$field)]
        if {$new eq "(unset)"} { set new "" }
        if {$new eq [dict get $o $field]} continue
        if {$new eq ""} {
            lappend cmds [list config unset {*}$tgt $cfgkey]
        } else {
            lappend sets $cfgkey=$new
        }
    }
    if {[llength $sets]} {
        lappend cmds [list config set {*}$tgt {*}$sets]
    }
    set desc [string trim $st($w,desc)]
    if {$desc ne [dict get $o desc]} {
        lappend cmds [list config set {*}$tgt description=$desc --property]
    }
    set profiles [string trim $st($w,profiles)]
    if {[join $profiles] ne [dict get $o profiles]} {
        lappend cmds [list profile assign {*}$tgt [join $profiles ,]]
    }
    exec_chain $w "update $r:$n" $cmds
}

proc ed::save_yaml {w} {
    variable st
    set key $st($w,key)
    lassign $key r p n
    set yaml [$w.nb.yaml.t get 1.0 end-1c]
    if {[string trim $yaml] eq ""} return
    setstatus $w "Saving YAML…"
    incus::run [list config edit {*}[act::target $key]] \
        [list ed::yaml_saved $w $key] 0 $yaml
}

proc ed::yaml_saved {w key ok out err} {
    lassign $key r p n
    if {!$ok} {
        ::log "FAILED: config edit $r:$n: [firstline $err]"
        setstatus $w "Saving YAML FAILED (your edits are kept)."
        tk_messageBox -parent [expr {[winfo exists $w] ? $w : "."}] -icon error \
            -title tkincus -message "config edit $r:$n failed" -detail $err
        return
    }
    ::log "ok: config edit $r:$n"
    setstatus $w "YAML saved."
    if {[winfo exists $w]} { $w.nb.yaml.t edit modified 0 }
    reload $w
    model::refresh $r
}

proc ed::selected_snaps {w} {
    return [$w.nb.snap.tree selection]
}

proc ed::snap_create {w} {
    variable st
    lassign $st($w,key) r p n
    set f [ui::form "Create snapshot of $r:$n" {
        {name "Snapshot name (empty = auto)" entry ""}
        {stateful "Stateful (include memory)" check 0}
    } $w]
    if {$f eq ""} return
    set argv [list snapshot create {*}[act::target $st($w,key)]]
    if {[dict get $f name] ne ""} { lappend argv [dict get $f name] }
    if {[dict get $f stateful]} { lappend argv --stateful }
    exec_chain $w "snapshot $r:$n" [list $argv] {info snap}
}

proc ed::snap_restore {w} {
    variable st
    lassign $st($w,key) r p n
    set snaps [selected_snaps $w]
    if {[llength $snaps] != 1} {
        setstatus $w "Select one snapshot to restore."
        return
    }
    set s [lindex $snaps 0]
    set ans [tk_messageBox -parent $w -icon warning -type yesno -default no \
                 -title "Restore snapshot" -message "Restore $r:$n to snapshot \"$s\"?" \
                 -detail "The current state of the instance is lost."]
    if {$ans ne "yes"} return
    exec_chain $w "restore $r:$n/$s" \
        [list [list snapshot restore {*}[act::target $st($w,key)] $s]]
}

proc ed::snap_rename {w} {
    variable st
    lassign $st($w,key) r p n
    set snaps [selected_snaps $w]
    if {[llength $snaps] != 1} {
        setstatus $w "Select one snapshot to rename."
        return
    }
    set s [lindex $snaps 0]
    set f [ui::form "Rename snapshot" [list [list name "New name" entry $s]] $w]
    if {$f eq "" || [dict get $f name] in [list "" $s]} return
    exec_chain $w "rename snapshot $r:$n/$s" \
        [list [list snapshot rename {*}[act::target $st($w,key)] $s [dict get $f name]]] {snap}
}

proc ed::snap_delete {w} {
    variable st
    lassign $st($w,key) r p n
    set snaps [selected_snaps $w]
    if {![llength $snaps]} {
        setstatus $w "Select snapshot(s) to delete."
        return
    }
    set ans [tk_messageBox -parent $w -icon warning -type yesno -default no \
                 -title "Delete snapshots" \
                 -message "Delete [llength $snaps] snapshot(s) of $r:$n?" \
                 -detail [join $snaps \n]]
    if {$ans ne "yes"} return
    set cmds [lmap s $snaps { list snapshot delete {*}[act::target $st($w,key)] $s }]
    exec_chain $w "delete snapshot(s) of $r:$n" $cmds {info snap}
}

# ---------------------------------------------------------------------------
# UI
# ---------------------------------------------------------------------------

namespace eval ui {
    variable seq 0
    variable tree .pw.top.tree
    variable ids        ;# array key -> item id (key = remote or {remote project name})
    variable keys       ;# array item -> key
    variable kind       ;# array item -> remote|inst
    variable form
    variable statustext ""
    variable autoid ""
    variable instbuttons {}
}

proc ui::build {} {
    variable tree
    variable instbuttons
    wm title . tkincus
    wm geometry . 1150x650
    ttk::style configure Treeview -rowheight [expr {[font metrics TkDefaultFont -linespace] + 6}]

    # --- menus
    option add *tearOff 0
    menu .mb
    . configure -menu .mb
    menu .mb.file
    .mb add cascade -label File -menu .mb.file -underline 0
    .mb.file add command -label "New instance…" -command act::launch -accelerator Ctrl+N
    .mb.file add command -label Refresh -command model::refresh_all -accelerator F5
    .mb.file add separator
    .mb.file add command -label Quit -command exit -accelerator Ctrl+Q
    menu .mb.inst
    .mb add cascade -label Instance -menu .mb.inst -underline 0
    inst_menu .mb.inst
    menu .mb.view
    .mb add cascade -label View -menu .mb.view -underline 0
    .mb.view add checkbutton -label "All projects" -variable ::cfg::allprojects \
        -command model::refresh_all
    menu .ctx
    inst_menu .ctx
    menu .rctx
    .rctx add command -label "Refresh" \
        -command {model::refresh [ui::selected_remote]}
    .rctx add command -label "New instance…" -command act::launch

    # --- toolbar
    set tb [ttk::frame .tb -padding {4 4}]
    set col 0
    foreach {txt cmd inst} {
        "New"       act::launch               0
        "Refresh"   model::refresh_all        0
        |           {}                        0
        "▶ Start"   {act::simple start}       1
        "■ Stop"    {act::simple stop}        1
        "⟳ Restart" {act::simple restart}     1
        "Pause"     {act::simple pause}       1
        |           {}                        0
        "Shell"     act::shell                1
        "Console"   act::console              1
        "Details"   act::details              1
        |           {}                        0
        "Snapshot"  act::snapshot             1
        "Copy/Move" act::copymove             1
        "Delete"    act::delete               1
    } {
        set w $tb.b[incr col]
        if {$txt eq "|"} {
            ttk::separator $w -orient vertical
            pack $w -side left -fill y -padx 4
            continue
        }
        ttk::button $w -text $txt -command $cmd -style Toolbutton
        pack $w -side left
        if {$inst} { lappend instbuttons $w }
    }
    ttk::label $tb.ivl -text "s"
    ttk::spinbox $tb.iv -from 0 -to 3600 -increment 5 -width 5 \
        -textvariable ::cfg::interval -command ui::schedule
    bind $tb.iv <Return> ui::schedule
    bind $tb.iv <FocusOut> ui::schedule
    ttk::label $tb.ivt -text "Auto-refresh:"
    ttk::checkbutton $tb.allp -text "All projects" -variable ::cfg::allprojects \
        -command model::refresh_all
    pack $tb.ivl $tb.iv $tb.ivt -side right
    pack $tb.allp -side right -padx 8

    # --- tree + log
    ttk::panedwindow .pw -orient vertical
    ttk::frame .pw.top
    ttk::treeview $tree -columns {status type project ipv4 mem cpu snaps} \
        -selectmode extended -yscrollcommand {.pw.top.y set}
    ttk::scrollbar .pw.top.y -command [list $tree yview]
    foreach {c txt w anchor} {
        #0      Name        200 w
        status  State       110 w
        type    Type        110 w
        project Project      90 w
        ipv4    IPv4        220 w
        mem     "Memory (used / limit)" 190 w
        cpu     CPU          80 center
        snaps   Snapshots    80 center
    } {
        $tree heading $c -text $txt -anchor $anchor
        $tree column $c -width $w -anchor $anchor -stretch [expr {$c eq "ipv4"}]
    }
    $tree tag configure remote  -font TkHeadingFont
    $tree tag configure offline -foreground gray50
    $tree tag configure Running -foreground forestgreen
    $tree tag configure Stopped -foreground gray45
    $tree tag configure Frozen  -foreground steelblue
    $tree tag configure Error   -foreground firebrick
    grid $tree .pw.top.y -sticky nsew
    grid columnconfigure .pw.top 0 -weight 1
    grid rowconfigure .pw.top 0 -weight 1

    ttk::frame .pw.log
    text .pw.log.t -height 6 -font TkFixedFont -state disabled -wrap none \
        -yscrollcommand {.pw.log.y set}
    ttk::scrollbar .pw.log.y -command {.pw.log.t yview}
    grid .pw.log.t .pw.log.y -sticky nsew
    grid columnconfigure .pw.log 0 -weight 1
    grid rowconfigure .pw.log 0 -weight 1
    .pw add .pw.top -weight 4
    .pw add .pw.log -weight 1

    ttk::label .status -textvariable ui::statustext -anchor w -padding {6 2}

    pack .tb -fill x
    pack .status -side bottom -fill x
    pack .pw -fill both -expand 1

    # --- bindings
    bind $tree <<TreeviewSelect>> ui::update_buttons
    bind $tree <Double-1> {
        if {[ui::kind_of [%W identify item %x %y]] eq "inst"} { act::details; break }
    }
    bind $tree <Button-3> {ui::context %x %y %X %Y}
    bind $tree <Delete> act::delete
    bind $tree <Return> act::details
    bind . <F5> model::refresh_all
    bind . <Control-n> act::launch
    bind . <Control-q> exit
    update_buttons
}

# Instance actions; shared by the Instance menu and the context menu.
proc ui::inst_menu {m} {
    $m add command -label Start   -command {act::simple start}
    $m add command -label Stop    -command {act::simple stop}
    $m add command -label "Force stop" -command {act::simple stop --force}
    $m add command -label Restart -command {act::simple restart}
    $m add command -label Pause   -command {act::simple pause}
    $m add command -label Resume  -command {act::simple resume}
    $m add separator
    $m add command -label "Shell"        -command act::shell
    $m add command -label "Text console" -command act::console
    $m add command -label "VGA console (VM)" -command act::vga
    $m add command -label "Details / edit…" -command act::details
    $m add command -label "Info"         -command {act::details info}
    $m add separator
    $m add command -label "Snapshot…"    -command act::snapshot
    $m add command -label "Copy / move…" -command act::copymove
    $m add command -label "Delete…"      -command act::delete
}

proc ui::context {x y X Y} {
    variable tree
    set item [$tree identify item $x $y]
    if {$item eq ""} return
    if {$item ni [$tree selection]} { $tree selection set $item }
    tk_popup [expr {[kind_of $item] eq "inst" ? ".ctx" : ".rctx"}] $X $Y
}

proc ui::kind_of {item} {
    variable kind
    if {[info exists kind($item)]} { return $kind($item) }
    return ""
}

proc ui::selected_instances {} {
    variable tree
    variable keys
    set out {}
    foreach item [$tree selection] {
        if {[kind_of $item] eq "inst"} { lappend out $keys($item) }
    }
    return $out
}

proc ui::selected_remote {} {
    variable tree
    variable keys
    set item [lindex [$tree selection] 0]
    if {$item eq ""} { return "" }
    return [lindex $keys($item) 0]
}

proc ui::inst_field {key field} {
    variable tree
    variable ids
    if {![info exists ids($key)]} { return "" }
    return [$tree set $ids($key) $field]
}

proc ui::update_buttons {} {
    variable instbuttons
    set state [expr {[llength [selected_instances]] ? "!disabled" : "disabled"}]
    foreach b $instbuttons { $b state $state }
}

proc ui::status {} {
    variable statustext
    variable tree
    if {![winfo exists $tree]} return
    set nr 0
    set ni 0
    set nrun 0
    foreach item [$tree children {}] {
        incr nr
        foreach c [$tree children $item] {
            incr ni
            if {[$tree set $c status] eq "Running"} { incr nrun }
        }
    }
    set statustext "$nr remote(s) · $ni instance(s), $nrun running"
    if {$incus::pending} { append statustext " · $incus::pending operation(s) in progress" }
    if {$model::lastrefresh ne ""} { append statustext " · last refresh $model::lastrefresh" }
}

# Make the top-level remote nodes match model::remotes.
proc ui::sync_remotes {} {
    variable tree
    variable ids
    variable keys
    variable kind
    set want [dict keys $model::remotes]
    foreach item [$tree children {}] {
        if {$keys($item) ni $want} { forget_subtree $item }
    }
    set idx 0
    foreach r $want {
        if {![info exists ids($r)]} {
            set item [$tree insert {} end -text $r -open 1 -tags {remote}]
            set ids($r) $item
            set keys($item) $r
            set kind($item) remote
            $tree set $item status "…"
            $tree set $item ipv4 [dg $model::remotes $r Addr]
        }
        $tree move $ids($r) {} $idx
        incr idx
    }
    status
}

proc ui::forget_subtree {item} {
    variable tree
    variable ids
    variable keys
    variable kind
    foreach c [$tree children $item] { forget_subtree $c }
    unset -nocomplain ids($keys($item)) kind($item) keys($item)
    $tree delete $item
}

proc ui::remote_error {r msg} {
    variable tree
    variable ids
    if {![info exists ids($r)]} return
    $tree set $ids($r) status "offline"
    $tree item $ids($r) -tags {remote offline}
    foreach c [$tree children $ids($r)] { $tree item $c -tags {offline} }
    ::log "$r: $msg"
    status
}

proc ui::set_remote_resources {r mem cpu} {
    variable tree
    variable ids
    if {![info exists ids($r)]} return
    $tree set $ids($r) mem $mem
    $tree set $ids($r) cpu $cpu
}

proc ui::set_remote_server {r text} {
    variable tree
    variable ids
    if {![info exists ids($r)]} return
    $tree set $ids($r) type $text
}

# Update the children of remote r with rows from model::inst_row, keeping
# existing items (and therefore selection / scroll position) stable.
proc ui::set_instances {r rows} {
    variable tree
    variable ids
    variable keys
    variable kind
    if {![info exists ids($r)]} return
    set parent $ids($r)
    set seen {}
    set nrun 0
    set rows [lsort -command {apply {{a b} {
        string compare -nocase "[dict get $a project]/[dict get $a name]" \
                               "[dict get $b project]/[dict get $b name]"
    }}} $rows]
    set idx 0
    foreach row $rows {
        set key [list $r [dict get $row project] [dict get $row name]]
        if {![info exists ids($key)]} {
            set item [$tree insert $parent end]
            set ids($key) $item
            set keys($item) $key
            set kind($item) inst
        }
        set item $ids($key)
        $tree item $item -text [dict get $row name] -tags [list [dict get $row status]]
        foreach col {status type project ipv4 mem cpu snaps} {
            $tree set $item $col [dict get $row $col]
        }
        $tree move $item $parent $idx
        incr idx
        lappend seen $item
        if {[dict get $row status] eq "Running"} { incr nrun }
    }
    foreach item [$tree children $parent] {
        if {$item ni $seen} { forget_subtree $item }
    }
    $tree item $parent -text "$r  ($nrun/[llength $rows])" -tags {remote}
    $tree set $parent status online
    update_buttons
    status
}

# Auto-refresh timer.
proc ui::schedule {} {
    variable autoid
    after cancel $autoid
    set s $::cfg::interval
    if {[string is integer -strict $s] && $s > 0} {
        set autoid [after [expr {$s * 1000}] ui::tick]
    }
}

proc ui::tick {} {
    model::refresh_all
    schedule
}

# Modal form dialog.  fields: list of {key label type default ?values?}
# with type in entry|combo|ecombo|check.  Returns a dict, or "" if cancelled.
proc ui::form {title fields {parent .}} {
    variable form
    variable seq
    set w .form[incr seq]
    toplevel $w
    wm title $w $title
    wm transient $w $parent
    wm resizable $w 1 0
    set f [ttk::frame $w.f -padding 12]
    pack $f -fill both -expand 1
    set row 0
    set first ""
    foreach fld $fields {
        lassign $fld key label type default values
        set form($w,$key) $default
        ttk::label $f.l$row -text $label
        set e $f.e$row
        switch -- $type {
            entry  { ttk::entry $e -textvariable ui::form($w,$key) -width 36 }
            combo  { ttk::combobox $e -textvariable ui::form($w,$key) -values $values -state readonly }
            ecombo { ttk::combobox $e -textvariable ui::form($w,$key) -values $values }
            check  { ttk::checkbutton $e -variable ui::form($w,$key) }
        }
        grid $f.l$row $e -sticky w -padx 4 -pady 3
        if {$type ne "check"} { grid configure $e -sticky ew }
        if {$first eq "" && $type in {entry ecombo}} { set first $e }
        incr row
    }
    grid columnconfigure $f 1 -weight 1
    set b [ttk::frame $f.buttons]
    ttk::button $b.ok -text OK -default active -command [list set ui::form($w,_done) 1]
    ttk::button $b.cancel -text Cancel -command [list set ui::form($w,_done) 0]
    pack $b.cancel $b.ok -side right -padx 4
    grid $b - -sticky e -pady {10 0}
    bind $w <Return> [list $b.ok invoke]
    bind $w <Escape> [list $b.cancel invoke]
    wm protocol $w WM_DELETE_WINDOW [list $b.cancel invoke]

    tkwait visibility $w
    catch {grab $w}
    if {$first ne ""} { focus $first }
    if {![info exists form($w,_done)]} { vwait ui::form($w,_done) }

    set result ""
    if {$form($w,_done)} {
        set result [dict create]
        foreach fld $fields {
            set key [lindex $fld 0]
            dict set result $key [string trim $form($w,$key)]
        }
    }
    catch {grab release $w}
    destroy $w
    array unset form $w,*
    return $result
}

# ---------------------------------------------------------------------------

proc main {} {
    ui::build
    model::refresh_all
    ui::schedule
}

if {![info exists ::tkincus_nomain]} { main }
