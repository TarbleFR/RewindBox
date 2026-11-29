#!/usr/bin/env python3
"""Model of MeloNX's audio output under host stalls: starvations against the host cushion policy.

    python3 tools/melonx/audio_cushion_sim.py [--seconds 203] [--seeds 5] [--lead 20,30,40] [--json out.json]

The producer is AudioProcessor.Wait as compiled (Ryujinx.Audio/Renderer/Dsp/AudioProcessor.cs: 5 ms periods paced by
the wall clock, waking every 1 ms, MaxBufferedFrames 5, TargetBufferedFrames 3, skipped periods), the consumer the
AVAudioPlayerNode of AppleHardwareDeviceSession (playAtTime + 20 ms once, then each scheduled 5 ms block played after the
previous; an empty queue plays silence and the next block plays at the next 5.333 ms I/O cycle). The stalls are those of
the managed producer threads: garbage-collector suspensions (counts and mean/max pauses of IPA 854: 132 gen0 of 15.6 ms
mean, 86 gen1 of 48.9 ms mean, max 58.7 / 134.9 ms) and late wake-ups (1085 late DSP periods of 6.8 ms mean). Policies:

- control: the current backend;
- rebuffer L: after a starvation longer than one I/O cycle, the node is paused and played again at the next I/O cycle
  once L ms are queued (the hold counts as starved time): the cushion is rebuilt instead of each block playing as it
  arrives. No block is dropped, duplicated
  or resampled; the guest's pacing is unchanged; the cost is up to L ms of output latency after the first starvation.

Reported, median [min-max] over seeds: host starvations and starved ms per minute, DSP late periods and skipped
periods, and the output latency (queued ms at each block's arrival: p50, p99, max). A model of the control loop, not an
iPhone measurement: the device's MeloNX-performance.log "audio" fields are the measurement that counts.
"""
import argparse
import heapq
import json
import random
import statistics

PERIOD = 5.0          # ms, Constants.AudioProcessorMaxUpdateTimeTarget
IO = 48000 and 256 / 48.0  # ms, the iOS I/O period of IPA 854 (5.333 ms)
MAX_BUFFERED, TARGET_BUFFERED = 5, 3
LATE_NS = 2.0         # ms, EmbeddedAudioPacing.LateThresholdNs
START_LEAD = 20.0     # ms, AppleHardwareDeviceSession: playAtTime + 0.020


def catch_up(buffered, now, state, max_buffered=MAX_BUFFERED, target_buffered=TARGET_BUFFERED, adaptive=0,
             decay_ms=20000.0, target_cap=None):
    """Periods to skip and the new (extra, changed) state: AudioProcessor.CatchUp of adapt_audio_catchup_bounds when
    adaptive is its MaxExtraFrames (5), upstream's fixed bounds when adaptive is 0. target_cap: the target gets at most
    that many of the extra frames (a wider hysteresis); None: all of them."""
    extra, changed = state
    if adaptive and extra and now - changed >= decay_ms:
        extra -= 1
        changed = now
    if buffered <= max_buffered + extra:
        return 0, (extra, changed)
    if adaptive and extra < adaptive:
        extra += 1
    changed = now
    target_extra = extra if target_cap is None else min(extra, target_cap)
    return (buffered - (target_buffered + target_extra) if buffered > max_buffered + extra else 0), (extra, changed)


def stalls(seed, seconds, correlated=None, late_scale=1.0, gc_scale=1.0):
    """Intervals (start, end) in ms during which the managed producer threads cannot run.

    correlated (fraction, duty, burst_s): that fraction of every kind of stall falls in bursts (area loads and shader
    compile waves: collections, compiles and late wake-ups together) covering `duty` of the time, each about burst_s
    long; the counts and pause lengths stay those of IPA 854. None: every stall independent and uniform (as before).
    late_scale, gc_scale: the share of late wake-ups and of collections left (1: IPA 854), to price a cause removed."""
    rng = random.Random(seed)
    events = []
    scale = seconds / 235.0  # the IPA 854 windows cover about 235 s
    bursts = []
    if correlated:
        fraction, duty, burst_s = correlated
        total = seconds * 1000
        count = max(1, round(total * duty / (burst_s * 1000)))
        for _ in range(count):
            start = rng.uniform(0, total - burst_s * 1000)
            bursts.append((start, start + burst_s * 1000))

    def when():
        if bursts and rng.random() < correlated[0]:
            b = bursts[rng.randrange(len(bursts))]
            return rng.uniform(*b)
        return rng.uniform(0, seconds * 1000)

    def lognormal(mean, sigma, cap):
        mu = mean / (2.718281828 ** (sigma * sigma / 2))
        return min(cap, rng.lognormvariate(__import__('math').log(mu), sigma))

    for count, mean, cap in ((132, 15.6, 58.7), (86, 48.9, 134.9)):
        for _ in range(round(count * scale * gc_scale)):
            start = when()
            events.append((start, start + lognormal(mean, 0.7, cap)))
    # Late wake-ups and CPU contention of the DSP thread alone (not every thread): modelled as producer stalls too.
    for _ in range(round(1085 * scale * late_scale)):
        start = when()
        events.append((start, start + LATE_NS + rng.expovariate(1 / 6.8)))
    events.sort()
    merged = []
    for s, e in events:
        if merged and s <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], e))
        else:
            merged.append((s, e))
    return merged


def run(seed, seconds, rebuffer_ms, max_buffered=MAX_BUFFERED, target_buffered=TARGET_BUFFERED, start_lead=START_LEAD,
        adaptive=0, decay_ms=20000.0, correlated=None, late_scale=1.0, gc_scale=1.0, target_cap=None):
    blocked = stalls(seed, seconds, correlated, late_scale, gc_scale)
    index = 0

    def resume_time(t):
        """The first time at or after t when the producer is not stalled."""
        nonlocal index
        while index < len(blocked) and blocked[index][1] <= t:
            index += 1
        if index < len(blocked) and blocked[index][0] <= t:
            return blocked[index][1]
        return t

    end = seconds * 1000
    # Producer state (AudioProcessor): _lastTime, _playbackEnds.
    now = 0.0
    last_time = 0.0
    playback_ends = 0.0
    late = skipped = periods = 0
    was_late = False
    state = (0, 0.0)      # adaptive: frames added to both bounds after skips, time of the last change
    arrivals = []  # times at which a 5 ms block reaches the host queue
    while now < end:
        now = resume_time(now) + 0.3  # render of one period
        arrivals.append(now)
        time_now = now
        if time_now > playback_ends:
            playback_ends = time_now
        playback_ends += PERIOD
        frames_behind = int((time_now - last_time) // PERIOD)
        buffered = int((playback_ends - time_now) // PERIOD) + frames_behind
        skip, state = catch_up(buffered, time_now, state, max_buffered, target_buffered, adaptive, decay_ms, target_cap)
        skipped += skip
        last_time += PERIOD * skip
        due = last_time + PERIOD
        while time_now < last_time + PERIOD:
            time_now = resume_time(time_now + 1.0)
        periods += 1
        is_late = time_now - due > LATE_NS
        if is_late and not was_late:
            late += 1
        was_late = is_late
        last_time += PERIOD
        now = time_now

    # Consumer: the player plays queued blocks back to back from its start; empty: silence, next block at an I/O cycle.
    queue_end = None      # time at which the queued audio runs out (None before the first start)
    playing_from = None
    starvations = 0
    starved = 0.0
    latencies = []
    pending = []          # blocks held while re-buffering
    rebuffering = False
    for t in arrivals:
        if queue_end is None:
            queue_end = t + start_lead + PERIOD
            latencies.append(start_lead)
            continue
        if rebuffering:
            pending.append(t)
            if len(pending) * PERIOD >= rebuffer_ms:
                # Played again at the next I/O cycle with the cushion queued: the hold is silence too.
                rebuffering = False
                resume = t + IO / 2
                starved += resume - silence_from
                queue_end = resume + len(pending) * PERIOD
                for held in pending:
                    latencies.append(queue_end - held)
                pending = []
            continue
        if t >= queue_end:
            gap = t - queue_end
            cycle = IO - ((t - queue_end) % IO) if gap > 0 else 0
            if gap > IO:  # heard: the device played silence for more than one I/O cycle
                starvations += 1
                if rebuffer_ms > 0:
                    rebuffering = True
                    silence_from = queue_end
                    pending = [t]
                    continue
                starved += gap + cycle
            queue_end = t + cycle + PERIOD
            latencies.append(cycle)
        else:
            latencies.append(queue_end - t)
            queue_end += PERIOD
    latencies.sort()
    minutes = seconds / 60
    return dict(starvationsPerMin=starvations / minutes, starvedMsPerMin=starved / minutes, dspLate=late,
                dspSkipped=skipped, latencyP50=latencies[len(latencies) // 2],
                latencyP99=latencies[int(len(latencies) * 0.99)], latencyMax=latencies[-1])


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--seconds', type=float, default=203)
    parser.add_argument('--seeds', type=int, default=5)
    parser.add_argument('--lead', default='20,30,40', help='re-buffer cushions to compare with the control, in ms')
    parser.add_argument('--dsp', default='',
                        help='DSP bounds to compare, MAX/TARGET/START_LEAD_MS[/ADAPTIVE_FRAMES[/DECAY_S[/TARGET_CAP]]][,...], '
                             'e.g. 5/3/20/5/20')
    parser.add_argument('--correlated', default='', help='FRACTION/DUTY/BURST_S: stalls in bursts (e.g. 0.7/0.2/8)')
    parser.add_argument('--late-scale', type=float, default=1.0, help='share of the late wake-ups left (1: IPA 854)')
    parser.add_argument('--gc-scale', type=float, default=1.0, help='share of the collections left (1: IPA 854)')
    parser.add_argument('--json')
    args = parser.parse_args()
    correlated = tuple(float(x) for x in args.correlated.split('/')) if args.correlated else None
    policies = [('control', (0.0, MAX_BUFFERED, TARGET_BUFFERED, START_LEAD, 0, 20.0, None))]
    policies += [(f'rebuffer {lead} ms', (float(lead), MAX_BUFFERED, TARGET_BUFFERED, START_LEAD, 0, 20.0, None)) for lead in args.lead.split(',') if lead]
    for spec in [s for s in args.dsp.split(',') if s]:
        m, g, s, *adapt = spec.split('/')
        decay = float(adapt[1]) if len(adapt) > 1 else 20.0
        cap = int(adapt[2]) if len(adapt) > 2 else None
        label = f'dsp {m}/{g} lead {s}' + (f' adaptive +{adapt[0]}' if adapt else '') + (f' decay {adapt[1]} s' if len(adapt) > 1 else '') + \
            (f' target +{cap}' if cap is not None else '')
        policies.append((label, (0.0, int(m), int(g), float(s), int(adapt[0]) if adapt else 0, decay, cap)))
    report = {}
    for name, (lead, m, g, s, adaptive, decay, *cap) in policies:
        rows = [run(seed, args.seconds, lead, m, g, s, adaptive, decay * 1000, correlated, args.late_scale, args.gc_scale,
                    cap[0] if cap else None)
                for seed in range(1, args.seeds + 1)]
        report[name] = rows
    keys = list(report['control'][0])
    print(f'{"policy":18}' + ''.join(f'{k:>22}' for k in keys))
    for name, rows in report.items():
        cells = []
        for k in keys:
            values = [r[k] for r in rows]
            cells.append(f'{statistics.median(values):.1f} [{min(values):.0f}-{max(values):.0f}]')
        print(f'{name:18}' + ''.join(f'{c:>22}' for c in cells))
    if args.json:
        with open(args.json, 'w') as out:
            json.dump(report, out, indent=1)


if __name__ == '__main__':
    main()
