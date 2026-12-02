# End-to-end smoke test against a real Incus daemon.  Run via tests/run.sh,
# which creates the running container tkt-1 on "local", a throw-away sshd
# reachable as SSH host "sshhost" (the same machine) and an unreachable SSH
# host "sshdead".  Expects a second remote "self" (any incus remote) too.
# Only tkt-* instances are touched.
set ::tkincus_nomain 1
fconfigure stdout -buffering line
source [lindex $argv 0]
set outdir [lindex $argv 1]
after 300000 {puts "WATCHDOG: test stuck"; puts [.log get 1.0 end]; exit 1}

set failures 0
proc check {what cond} {
    set ok [uplevel 1 [list expr $cond]]
    puts [format "%-4s %s" [expr {$ok ? "ok" : "FAIL"}] $what]
    if {!$ok} { incr ::failures }
}
proc shot {name} { update; catch {exec import -window root $::outdir/$name.png} }
proc sleep {ms} { after $ms {set ::tick 1}; vwait ::tick }
# Wait until every coroutine (= every incus call in flight) has finished.
proc idle {} {
    sleep 200
    while {[llength [info commands ::job*]]} { sleep 100 }
}
proc sh {cmd} { exec sh -c $cmd 2>@1 }
# incus as the test runs it (tests/run.sh: $INCUS, e.g. "sudo -n incus")
proc cli {args} { sh "$::env(INCUS) [join $args]" }
proc cfgget {key} { cli config get tkt-1 $key }
proc row {id col} { .tree set $id $col }
# Text of the activity indicator, "" when hidden.
proc busy {} { expr {[winfo manager .tb.busy] ne "" ? [.tb.busytext cget -text] : ""} }
# State of an instance row, without the symbol in front of it.
proc state {id} { lindex [row $id status] end }
# Answer the next form with the given values, as soon as it appears.
proc answer {vals} { after 300 [list answer_when_open $vals] }
proc answer_when_open {vals} {
    set w [lindex [lsort -dictionary [lsearch -all -inline [winfo children .] .form*]] end]
    if {$w eq ""} {
        after 200 [list answer_when_open $vals]
        return
    }
    foreach {k v} $vals { set ::form($w,$k) $v }
    set ::form($w,done) 1
}
# Message boxes are answered "yes" and recorded.
rename tk_messageBox _tk_messageBox
proc tk_messageBox {args} {
    set ::lastmsg [dict get $args -message]
    set ::lastdetail [expr {[dict exists $args -detail] ? [dict get $args -detail] : ""}]
    puts "     msgbox: $::lastmsg -- [firstline $::lastdetail]"
    return yes
}
# Run an incus call in a coroutine and wait for its result.
proc incus_wait {args} {
    go apply {{argv} { set ::result [incus {*}$argv] }} $args
    idle
    return $::result
}

set cfg(timeout) 5000
set T local/default/tkt-1
main
idle
shot 01-main

puts "== main window"
check "remote local online" {[row local status] eq "online"}
check "tkt-1 running with IP" {[state $T] eq "Running" && [string match 10.* [row $T ipv4]]}
check "state with symbol" {[row $T status] eq "\u25b6 Running"}
check "host memory shown" {[string match "* / *GiB" [row local mem]]}
# The icon property is on Tk's wrapper window, found by title.
regexp {Window id: (0x[0-9a-f]+)} [sh {xwininfo -name tkincus}] -> wrapper
check "window icon set (64 px)" {[string match "*Icon (64 x 64)*" [sh "xprop -id $wrapper _NET_WM_ICON"]]}
check "columns" {[.tree cget -columns] eq {status type ipv4 mem cpu}}
set texts [lmap b $::instbuttons {$b cget -text}]
check "toolbar like virt-manager" {$texts eq [list "\u2139 Open" "\u25b6 Start" "\u2016 Pause" "\u25a0 Stop" "\u25be" "\u276f Shell" "\u25a3 Console"]}
check "Stop drop-down" {[.tb.more.m entrycget 0 -label] eq "Restart" && [.tb.more.m entrycget 1 -label] eq "Force stop"}
check "no glyphs in instance menu" {[.instmenu entrycget 0 -label] eq "Open"}
check "menu bar" {[lmap i {0 1 2 3 4} {.mb entrycget $i -label}] eq {File Edit Instance View Help}}
check "accelerators shown" {[.mb.file entrycget 0 -accelerator] eq "Ctrl+N"}
set cfg(showlog) 0; show_log; update
check "View > Show log hides the log" {![winfo ismapped .log]}
set cfg(showlog) 1; show_log; update
check "View > Show log shows it again" {[winfo ismapped .log]}
check "preferences read from the config file" {$cfg(incus) eq $env(INCUS) && [string match "ssh -F *" $cfg(ssh)]}
check "Preferences… in the Edit menu" {[.mb.edit entrycget end -label] eq "Preferences\u2026"}

puts "== preferences"
answer {term {foot} interval 10 showlog 0}
act_preferences; idle
update
check "preferences applied" {$cfg(term) eq "foot" && $cfg(interval) == 10 && ![winfo ismapped .log]}
set saved [sh "cat $cfg(conffile)"]
check "preferences saved" {[string match "*term foot*" $saved] && [string match "*interval 10*" $saved]
                           && [string match "*incus {$cfg(incus)}*" $saved]}
answer {term {xterm -e} interval 0 showlog 1}
act_preferences; idle
update
check "preferences restored" {$cfg(term) eq "xterm -e" && $cfg(interval) == 0 && [winfo ismapped .log]}
check "toolbar disabled without selection" {[[lindex $::instbuttons 0] instate disabled]}
.tree selection set $T
update
check "toolbar enabled with selection" {![[lindex $::instbuttons 0] instate disabled]}

puts "== stop / start"
act stop; idle
check "tkt-1 stopped" {[state $T] eq "Stopped"}
check "selection kept across refresh" {[.tree selection] eq $T}
act start; idle
check "tkt-1 running again" {[state $T] eq "Running"}

puts "== details window: settings page"
# Set fields of the Settings page of window w.
proc fields {w vals} { foreach {k v} $vals { field $w $k $v } }
act_settings; idle
set w $::win($T)
check "Edit > Settings opens the Settings page" {[$w.side selection] eq "settings"}
check "settings page loaded" {[info exists ::loaded($w)] && [field $w profiles] eq "default"}
update
set f $w.p.settings
check "fields fill the width" {[winfo width $f.v1] > [winfo width $f] / 2}
check "autostart is a check box, description a text" {[winfo class $f.v3] eq "TCheckbutton" && [winfo class $f.v4] eq "Text"}
check "autostart shows false when unset" {[field $w boot.autostart] eq "false"}
fields $w {limits.cpu 1 limits.memory 300MiB boot.autostart true description "set by test\nsecond line"}
go details_apply $w $T; idle
check "limits applied" {[cfgget limits.memory] eq "300MiB" && [cfgget limits.cpu] eq "1"}
check "autostart applied" {[cfgget boot.autostart] eq "true" && [field $w boot.autostart] eq "true"}
check "two-line description applied" {[cfgget "description --property"] eq "set by test\nsecond line"}
check "tree shows limit" {[string match "* / 300MiB" [row $T mem]]}
check "page shows the applied values" {$::page($w,limits.memory) eq "300MiB"}
fields $w {limits.cpu "" limits.memory "" boot.autostart false description ""}
go details_apply $w $T; idle
check "limits unset" {[cfgget limits.memory] eq ""}
check "autostart set to false" {[cfgget boot.autostart] eq "false"}
fields $w {limits.cpu banana}
go details_apply $w $T; idle
check "bad value reported" {[string match "update*failed" $::lastmsg]}
check "a failed apply keeps the values to correct" {$::page($w,limits.cpu) eq "banana"}
details_fill $w
check "Revert" {$::page($w,limits.cpu) eq ""}

puts "== details window: toolbar"
details_act $w $T stop; idle
check "Stop from the details window" {[state $T] eq "Stopped" && [string match "*STOPPED*" [$w.p.info.t get 1.0 end]]}
details_act $w $T start; idle
check "Start from the details window" {[state $T] eq "Running"}
check "details toolbar" {[lmap b [winfo children $w.tb] {expr {[winfo class $b] eq "TButton" ? [$b cget -text] : [continue]}}] eq [list "\u25b6 Start" "\u2016 Pause" "\u25a0 Stop" "\u27f3 Restart" "Force stop" "\u276f Shell" "\u25a3 Console"]}
check "sidebar order" {[$w.side children {}] eq {info settings yaml snap}}

puts "== details window: info, yaml"
details $T info
check "reopen raises the same window, Info page" {$::win($T) eq $w && [$w.side selection] eq "info"}
check "info loaded" {[string match "Name: tkt-1*" [$w.p.info.t get 1.0 end]]}
check "info highlighted" {"key" in [$w.p.info.t tag names 1.0]}
set t $w.p.yaml.t
set yaml [$t get 1.0 end-1c]
$t delete 1.0 end
$t insert end [string map [list "config:\n" "config:\n  user.test: yaml-ok\n"] $yaml]
go details_load $w $T; idle
check "unsaved edits survive reload" {[string match *yaml-ok* [$t get 1.0 end]]}
check "yaml highlighted" {"key" in [$t tag names 1.0] && [llength [$t tag ranges string]] > 0}
$t insert 1.0 "  new.key: 'x'\n"
focus -force $t
update
event generate $t <KeyRelease>
check "highlighting follows edits" {"key" in [$t tag names 1.2] && "string" in [$t tag names 1.12]}
$t delete 1.0 2.0
go details_save $w $T; idle
check "yaml saved" {[cfgget user.test] eq "yaml-ok" && ![$t edit modified]}
$t insert 1.0 "not: valid: yaml\n"
go details_save $w $T; idle
check "invalid yaml reported, edits kept" {[string match "saving YAML*" $::lastmsg] && [string match not:* [$t get 1.0 end]]}
details_reload $w $T 1; idle
check "discard restores yaml" {![string match not:* [$t get 1.0 end]]}
$w.side selection set yaml
shot 02-yaml

puts "== details: snapshots"
answer {name snapA}
go snap_create $w $T; idle
check "snapshot created" {[$w.p.snap.t exists snapA] && [$w.side item snap -text] eq "Snapshots (1)"}
$w.p.snap.t selection set snapA
go snap_restore $w $T; idle
check "snapshot restored" {[string match "*ok: restore $T/snapA*" [.log get 1.0 end]]}
$w.side selection set snap
shot 03-snapshots
$w.p.snap.t selection set [$w.p.snap.t children {}]
go snap_delete $w $T; idle
check "snapshots deleted" {[$w.p.snap.t children {}] eq ""}
details_close $w $T
check "window closed" {![winfo exists $w]}
cli config unset tkt-1 user.test

puts "== launch, delete"
.tree selection set self
answer {conn self name tkt-4 image images:alpine/3.22 mem 256MiB start 0}
act_launch
check "indicator while loading the image list" {[busy] eq "loading the image list of self\u2026"}
idle
check "tkt-4 created with limit" {[.tree exists self/default/tkt-4] && [string match "* / 256MiB" [row self/default/tkt-4 mem]]}
check "image list from the CLI" {"images:alpine/3.22" in $::images(self) && [llength $::images(self)] > 20}
check "image list without other architectures" {[lsearch -glob $::images(self) */arm64] < 0}
.tree selection set self/default/tkt-4
act_delete; idle
check "tkt-4 deleted" {![.tree exists self/default/tkt-4]}

puts "== warnings on stderr do not break JSON"
# Like incus's first-run notice or an ssh warning: printed on stderr.
set saved $cfg(incus)
set cfg(incus) [list sh -c {echo "To start your first container, try: incus launch images:debian/13" >&2; exec "$@"} x {*}$saved]
go apply {{} { set ::result [incus_json local list local: --format json] }}
idle
check "JSON parsed despite a notice on stderr" {[lindex $::result 0] && [llength [lindex $::result 1]] > 0}
go apply {{} { set ::result [incus_json local list nosuchremote: --format json] }}
idle
check "errors still report stderr" {![lindex $::result 0] && [string match "*nosuchremote*" [lindex $::result 1]]}
set cfg(incus) $saved

puts "== activity indicator"
# A slow action that writes progress like incus launch (\r-separated).
check "no indicator when idle" {[busy] eq ""}
set saved $cfg(incus)
set cfg(incus) [list sh -c {sleep 0.5; printf 'Retrieving image: rootfs: 42%% (1MB/s)\r'; sleep 1.5} x]
go act_run local "create test image on local" launch images:test local:x
set cfg(incus) $saved
check "indicator shows the action at first" {[busy] eq "create test image on local\u2026"}
sleep 1000
check "then the progress output" {[busy] eq "Retrieving image: rootfs: 42% (1MB/s)"}
idle
check "indicator gone when done" {[busy] eq ""}

puts "== table layout"
foreach geom {800x500 1250x650} {
    wm geometry . $geom
    sleep 300
    set widths [lmap c {#0 status type ipv4 mem cpu} {.tree column $c -width}]
    set sum [tcl::mathop::+ {*}$widths]
    check "$geom: columns fill the tree ($sum of [winfo width .tree] px)" {abs($sum - [winfo width .tree]) < 12}
    check "$geom: ipv4 is 4x type" {abs([.tree column ipv4 -width] - 4*[.tree column type -width]) < 8}
    shot "04-table-$geom"
}
wm geometry . 1150x650

puts "== shell / console commands"
check "default terminal is xterm" {$cfg(term) eq "xterm -e"}
set cfg(term) [list sh -c {echo "$@" >> /tmp/tkincus-term.out} x]
file delete /tmp/tkincus-term.out
.tree selection set $T
act_shell
act_console
sleep 500
set out [sh {cat /tmp/tkincus-term.out}]
check "shell command" {[string match "*incus exec local:tkt-1 --project default -- sh -c *" $out]}
check "console command" {[string match "*incus console local:tkt-1 --project default*" $out]}

puts "== SSH hosts"
set S sshhost/default/tkt-1
check "sshhost online" {[row sshhost status] eq "online"}
check "sshhost address" {[row sshhost ipv4] eq "ssh tktest"}
check "tkt-1 listed through ssh" {[.tree exists $S] && [string match 10.* [row $S ipv4]]}
check "host memory through ssh" {[string match "* / *GiB" [row sshhost mem]]}
check "sshdead offline" {[row sshdead status] eq "offline"}
check "ssh error in log" {[string match "*sshdead: ssh: connect to host*" [.log get 1.0 end]]}
check "shared ssh connection running" {![catch {sh "$cfg(ssh) -o ControlPath=$cfg(rundir)/%C -O check tktest"}]}

set words [list "a b" "it's" {$HOME} {q"uote} {back\slash} "new\nline" {;ls} {`id`}]
lassign [incus_wait sshhost exec local:tkt-1 --project default -- printf {%s|} {*}$words] ok out
check "arguments survive ssh quoting" {$ok && $out eq "[join $words |]|"}
lassign [incus_wait -in "line 1\nit's \$HOME\n" sshhost exec local:tkt-1 --project default -- cat] ok out
check "stdin through ssh" {$ok && $out eq "line 1\nit's \$HOME\n"}

.tree selection set $S
act stop; idle
check "stop through ssh" {[cli list tkt-1 -f csv -c s] eq "STOPPED" && [state $S] eq "Stopped"}
act start; idle
check "start through ssh" {[state $S] eq "Running"}
act_settings; idle
set w $::win($S)
fields $w {limits.memory 200MiB}
go details_apply $w $S; idle
check "settings through ssh" {[cfgget limits.memory] eq "200MiB"}
cli config unset tkt-1 limits.memory
act_details; idle
check "details through ssh" {[string match "Name: tkt-1*" [$w.p.info.t get 1.0 end]] && [string match "*architecture:*" [$w.p.yaml.t get 1.0 end]]}
answer {name viassh}
go snap_create $w $S; idle
check "snapshot through ssh" {[$w.p.snap.t exists viassh]}
$w.p.snap.t selection set viassh
go snap_delete $w $S; idle
check "snapshot deleted through ssh" {![$w.p.snap.t exists viassh]}
details_close $w $S

file delete /tmp/tkincus-term.out
act_shell
sleep 500
set out [sh {cat /tmp/tkincus-term.out}]
check "ssh shell command uses -t and local:" {[string match "*ssh *-t* tktest *incus* *exec* *local:tkt-1*" $out]}

puts "== VGA console through an SSH tunnel"
# tkt-1 is a container, so the server refuses VGA: the error proves the
# request went through the tunnel.  (A fake remote-viewer is on PATH.)
go vga_over_ssh $S; idle
check "VGA request reached the server" {[string match "*only supported by virtual machines*" $::lastdetail]}
check "forward and temp config removed" {[glob -nocomplain $cfg(rundir)/vga-*] eq "" && ![string match *vga-* [sh {ss -xl}]]}

puts "== add / remove SSH host"
answer {name sshtmp dest tktest}
act_add_host; idle
check "added host is online" {[.tree exists sshtmp] && [row sshtmp status] eq "online"}
check "hosts file updated" {[string match "*sshtmp tktest /var/lib/incus/unix.socket*" [sh "cat $cfg(hostsfile)"]]}
.tree selection set sshtmp
act_remove_host
# sshtmp and sshhost share one ssh connection (same destination): removing
# sshtmp closes it, and the refresh reconnects sshhost.
set closed [catch {sh "$cfg(ssh) -o ControlPath=$cfg(rundir)/%C -O check tktest"}]
idle
check "removing a host closes its ssh connection" {$closed}
check "removed host gone" {![.tree exists sshtmp] && ![string match *sshtmp* [sh "cat $cfg(hostsfile)"]]}
check "other host on the same destination reconnects" {[row sshhost status] eq "online"}

shot 05-ssh

puts "== offline remote"
if {[.tree exists deadhost]} {
    check "deadhost offline" {[row deadhost status] eq "offline"}
}

puts "== quit closes ssh connections"
check "ssh connection open before quit" {![catch {sh "$cfg(ssh) -o ControlPath=$cfg(rundir)/%C -O check tktest"}]}
rename exit real_exit
proc exit {args} {}
quit
rename exit {}
rename real_exit exit
check "no ssh connection left after quit" {[catch {sh "$cfg(ssh) -o ControlPath=$cfg(rundir)/%C -O check tktest"}]}

puts "\n$failures failure(s)"
exit [expr {$failures > 0}]
