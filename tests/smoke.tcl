# End-to-end smoke test against a real Incus daemon.  Run via tests/run.sh.
# Needs remote "local" with a running container t1 and a stopped container
# t2, and a second remote "self" (any incus remote).
# It creates and deletes t4 on "self" and snapshots on t1.
set ::tkincus_nomain 1
fconfigure stdout -buffering line
source [lindex $argv 0]
set outdir [lindex $argv 1]
after 240000 {puts "WATCHDOG: test stuck"; puts [.log get 1.0 end]; exit 1}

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
proc row {id col} { .tree set $id $col }
# Answer the next form with the given values.
proc answer {vals} {
    after 300 [list apply {{vals} {
        set w [lindex [lsort -dictionary [lsearch -all -inline [winfo children .] .form*]] end]
        foreach {k v} $vals { set ::form($w,$k) $v }
        set ::form($w,done) 1
    }} $vals]
}
# Message boxes are answered "yes" and recorded.
rename tk_messageBox _tk_messageBox
proc tk_messageBox {args} {
    set ::lastmsg [dict get $args -message]
    puts "     msgbox: $::lastmsg"
    return yes
}

set cfg(interval) 0
set cfg(timeout) 3000
main
idle
shot 01-main

puts "== main window"
check "remote local online" {[row local status] eq "online"}
check "t1 running with IP" {[row local/default/t1 status] eq "Running" && [string match 10.* [row local/default/t1 ipv4]]}
check "t2 stopped" {[row local/default/t2 status] eq "Stopped"}
check "host memory shown" {[string match "* / *GiB" [row local mem]]}
check "toolbar glyphs" {[[lindex $::instbuttons 0] cget -text] eq "\u25b6 Start"}
check "no glyphs in context menu" {[.ctx entrycget 1 -label] eq "Start"}
check "toolbar disabled without selection" {[[lindex $::instbuttons 0] instate disabled]}
.tree selection set local/default/t1
update
check "toolbar enabled with selection" {![[lindex $::instbuttons 0] instate disabled]}

puts "== stop / start"
act stop; idle
check "t1 stopped" {[row local/default/t1 status] eq "Stopped"}
check "selection kept across refresh" {[.tree selection] eq "local/default/t1"}
act start; idle
check "t1 running again" {[row local/default/t1 status] eq "Running"}

puts "== settings"
answer {limits.cpu 1 limits.memory 300MiB description "set by test"}
act_settings; idle
check "limits applied" {[sh {sudo -n incus config get t1 limits.memory}] eq "300MiB" && [sh {sudo -n incus config get t1 limits.cpu}] eq "1"}
check "description applied" {[sh {sudo -n incus config get t1 description --property}] eq "set by test"}
check "tree shows limit" {[string match "* / 300MiB" [row local/default/t1 mem]]}
answer {limits.cpu "" limits.memory "" description ""}
act_settings; idle
check "limits unset" {[sh {sudo -n incus config get t1 limits.memory}] eq ""}
answer {limits.cpu banana}
act_settings; idle
check "bad value reported" {[string match "update*failed" $::lastmsg]}

puts "== details: yaml"
act_details; idle
set w $::win(local/default/t1)
check "opens on the Info tab" {[$w.nb select] eq "$w.nb.info"}
check "info loaded" {[string match "Name: t1*" [$w.nb.info.t get 1.0 end]]}
set t $w.nb.yaml.t
set yaml [$t get 1.0 end-1c]
$t delete 1.0 end
$t insert end [string map [list "config:\n" "config:\n  user.test: yaml-ok\n"] $yaml]
go d_load $w local/default/t1; idle
check "unsaved edits survive reload" {[string match *yaml-ok* [$t get 1.0 end]]}
go d_save $w local/default/t1; idle
check "yaml saved" {[sh {sudo -n incus config get t1 user.test}] eq "yaml-ok" && ![$t edit modified]}
$t insert 1.0 "not: valid: yaml\n"
go d_save $w local/default/t1; idle
check "invalid yaml reported, edits kept" {[string match "saving YAML*" $::lastmsg] && [string match not:* [$t get 1.0 end]]}
d_reload $w local/default/t1 1; idle
check "discard restores yaml" {![string match not:* [$t get 1.0 end]]}
$w.nb select $w.nb.yaml
shot 02-yaml

puts "== details: snapshots"
answer {name snapA}
go snap_create $w local/default/t1; idle
check "snapshot created" {[$w.nb.snap.t exists snapA]}
$w.nb.snap.t selection set snapA
go snap_restore $w local/default/t1; idle
check "snapshot restored" {[string match "*ok: restore local/default/t1/snapA*" [.log get 1.0 end]]}
$w.nb select $w.nb.snap
shot 03-snapshots
$w.nb.snap.t selection set [$w.nb.snap.t children {}]
go snap_delete $w local/default/t1; idle
check "snapshots deleted" {[$w.nb.snap.t children {}] eq ""}
details local/default/t1 info
check "reopen raises same window" {$::win(local/default/t1) eq $w && [$w.nb select] eq "$w.nb.info"}
d_close $w local/default/t1
check "window closed" {![winfo exists $w]}
sh {sudo -n incus config unset t1 user.test}

puts "== launch, delete"
.tree selection set self
answer {remote self name t4 image images:alpine/3.22 mem 256MiB start 0}
act_launch; idle
check "t4 created with limit" {[.tree exists self/default/t4] && [string match "* / 256MiB" [row self/default/t4 mem]]}
.tree selection set self/default/t4
act_delete; idle
check "t4 deleted" {![.tree exists self/default/t4]}

puts "== table layout"
check "columns" {[.tree cget -columns] eq {status type ipv4 mem cpu}}
foreach geom {800x500 1250x650} {
    wm geometry . $geom
    sleep 300
    set widths [lmap c {#0 status type ipv4 mem cpu} {.tree column $c -width}]
    set sum [tcl::mathop::+ {*}$widths]
    check "$geom: columns fill the tree ($sum of [winfo width .tree] px)" {abs($sum - [winfo width .tree]) < 12}
    check "$geom: ipv4 is 4x type" {abs([.tree column ipv4 -width] - 4*[.tree column type -width]) < 8}
    shot "04-table-$geom"
}

puts "== shell / console commands"
set cfg(term) [list sh -c {echo "$@" >> /tmp/tkincus-term.out} x]
file delete /tmp/tkincus-term.out
.tree selection set local/default/t1
act_shell
act_console
sleep 500
set out [sh {cat /tmp/tkincus-term.out}]
check "shell command" {[string match "*incus exec local:t1 --project default -- sh -c *" $out]}
check "console command" {[string match "*incus console local:t1 --project default*" $out]}

puts "== offline remote"
if {[.tree exists deadhost]} {
    check "deadhost offline" {[row deadhost status] eq "offline"}
}

puts "\n$failures failure(s)"
exit [expr {$failures > 0}]
