#!/bin/bash
# Card 151 off-CPU probe run (r150.sh copy): r151.sh ID BIN GAME. perf record cycles:u 1999 Hz with
# user fp callchains + switch events + every page/major fault, under l151.py (state poller, n.log
# timestamps, guard). Headless s1, capped slot. Out tmp/ownmiss3/g151/ID.
S=$(cd "$(dirname "$0")" && pwd)
T=/mnt/based_backup/Repos/ps-recomp/tmp; G=/mnt/based_backup/Games/PS2; id=$1; B=$T/ownmiss3/g16/$2; game=$3
o=$T/ownmiss3/g151/$id
mkdir -p $T/ownmiss3/g151 && mkdir "$o" || { echo "dir exists $o"; exit 1; }
cd "$o" || exit 1
case $game in
nt) ISO="/mnt/based_backup/Repos/reverse_engineering/Nicktoons Unite!/Nicktoons Unite! (USA).iso"
	cp -r $T/ownmiss3/g59/c60a/data data || exit 1
	cp $T/ownmiss3/g95/t101-nt-rL1/data/discs/*/vu1-capture.bin data/discs/*/ || exit 1
	STATE=$T/ownmiss3/g59/f28400.state; F=29000; P=""; HWP=0 ;;
gt4w) ISO="$G/Gran Turismo 4/Gran Turismo 4 (USA) (v2.00).iso"
	mkdir -p data/discs && cp -r $T/gt4/warm-data-124/discs/SCUS-97328.76cdcb4eb732dd7f data/discs/ || exit 1
	STATE=$T/ownmiss3/g71/gt4w-f3000.state; F=4200; P="$(tr -d ' \n' < $T/gt4/race-saved.txt)"; HWP=1 ;;
jak) ISO="$G/Jak and Daxter - The Precursor Legacy/Jak and Daxter - The Precursor Legacy .iso"
	cp -r $T/jak/s0/n4/data data || exit 1
	STATE=$T/ownmiss3/g71/jak-f1800.state; F=2700; P="$(cat $T/jak/s0/n2.press)"; HWP=1 ;;
*) exit 2 ;;
esac
bash $T/ob0/sp1/aca_wait.sh > /dev/null 2>&1
date +%s%N > start.ns
PS_PERF_MAP=1 PS_PRESS="$P" PS_HWP=$HWP PS_DATA=$o/data PS_HEADLESS=1 SDL_AUDIODRIVER=dummy PS_SHOT=99999 PS_FRAMES=$F \
	PS_STATE=-1,2,$STATE PS_STATS=2 PS_GST_STATS=1 PS_PACE=60 PS_SCALE=1 \
	timeout -k 15 900 taskset -c 4-7,12-15 systemd-run --user --scope -q -p MemoryMax=8G nice -n 19 \
	python3 -I $S/l151.py $o $T/guard/guard.py -- \
	perf record -q -k mono --switch-events --call-graph fp --user-callchains \
	-e cpu/cycles,freq=1999/u -e page-faults/period=1/u -e major-faults/period=1/u \
	-o $o/perf.data -- "$B" "$ISO"
rc=$?
pid=$(head -1 poll.log | cut -d' ' -f2)
ms=$(( ($(date +%s%N) - $(cat start.ns)) / 1000000 ))
echo "rc $rc ms $ms fatal $(grep -ac 'fatal\|unmapped' n.log) conv $(grep -ac ' converting' n.log) vuload $(grep -ac 'mid-run VU load' n.log) rss $(grep -a ' rss ' guard.log | tail -1 | sed 's/.*rss //')" > done
mv data/discs/*/native.x64_sysv.bin "$o/" && mv "/tmp/perf-$pid.map" "$o/perf.map"
ls -la "$o" | grep -E 'native|perf.map|poll.log|perf.data' >> done
rm -rf data
cat done
