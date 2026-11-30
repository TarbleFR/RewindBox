#!/usr/bin/env python3
"""Garde de cadence S2Arm : le GPU attend-il du travail déjà soumis ?

Lit un host.log S2Arm (moteur 0641 ou plus récent pour [rb-overlap]) et, par
fenêtre de 300 images, met côte à côte la durée d'image, le temps de soumission,
le temps GPU, l'attente du GPU avec du travail déjà remis (held) et le sommeil
du jeu sur ses barrières GPU. Une fenêtre est « retenue » quand le GPU n'est
pas saturé, que l'image dépasse une vsync et que l'attente dépasse le seuil :
c'est la signature de la course Mario Kart World de l'IPA 857 (30 images/s
avec 12 ms de GPU).

Sortie 1 si plus de --max-share des fenêtres chargées sont retenues.
Aucune donnée privée n'est écrite : seulement des nombres par fenêtre.
"""
import argparse
import re
import sys

TIMING = re.compile(r"timing up to frame (\d+): frame time p50 ([\d.]+) / p95 ([\d.]+).*?"
                    r"submit\+present p50 ([\d.]+).*?GPU p50 ([\d.]+) / p95 ([\d.]+).*?thermal state (\d)")
OVERLAP = re.compile(r"\[rb-overlap\] frame=(\d+) frames=\d+ command_buffers=([\d.]+) gpu_busy_ms=([\d.]+) "
                     r"idle_gaps=[\d.]+ starved_ms=([\d.]+) held_ms=([\d.]+)")
SPEED = re.compile(r"\[rb-speed\] up to present (\d+): game speed ([\d.]+) %.*?; ([\d.]+) presents a second")
ACQUIRE = re.compile(r"\[rb-acquire\] acquires (\d+):.*?on another sync (\d+) \(([\d.]+) ms\)")
BATCH = re.compile(r"\[rb-commit-batch\] (trial \d+ ended.*?batches (?:kept|left off)|frame=(\d+) batches=(\d) phase=(\d) "
                   r"commits=([\d.]+) buffers=([\d.]+))")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("log")
    ap.add_argument("--held-ms", type=float, default=6.0, help="attente GPU par image au-delà de laquelle la fenêtre est retenue (6)")
    ap.add_argument("--frame-ms", type=float, default=18.0, help="durée d'image p50 à partir de laquelle la fenêtre compte (18)")
    ap.add_argument("--gpu-ms", type=float, default=15.0, help="GPU p50 en dessous duquel le GPU n'est pas saturé (15)")
    ap.add_argument("--max-share", type=float, default=0.25, help="part tolérée de fenêtres retenues (0,25)")
    args = ap.parse_args()

    timing, overlap, speed, sleeps, trials, modes = {}, {}, {}, [], [], {}
    with open(args.log, errors="replace") as fh:
        for line in fh:
            m = TIMING.search(line)
            if m:
                timing[int(m[1])] = tuple(float(m[i]) for i in range(2, 7)) + (int(m[7]),)
                continue
            m = OVERLAP.search(line)
            if m:
                overlap[int(m[1])] = tuple(float(m[i]) for i in range(2, 6))
                continue
            m = SPEED.search(line)
            if m:
                speed[int(m[1])] = (float(m[2]), float(m[3]))
                continue
            m = ACQUIRE.search(line)
            if m:
                sleeps.append((int(m[1]), int(m[2]), float(m[3])))
                continue
            m = BATCH.search(line)
            if m:
                if m[2]:
                    modes[int(m[2])] = (int(m[3]), int(m[4]), float(m[5]), float(m[6]))
                else:
                    trials.append(m[1])

    if not overlap:
        print("aucune ligne [rb-overlap] : moteur antérieur à 0641, garde non applicable")
    print("image  therm  image_p50  soumis_p50  gpu_p50  tampons  gpu_occupé  affamé  retenu  i/s    lots  verdict")
    loaded = held = 0
    for frame in sorted(timing):
        ft, _ft95, sub, gpu, _gpu95, therm = timing[frame]
        cbs, busy, starved, hold = overlap.get(frame, (float("nan"),) * 4)
        pps = speed.get(frame, (float("nan"), float("nan")))[1]
        mode = modes.get(frame)
        verdict = ""
        if frame in overlap and ft >= args.frame_ms and ft < 120:
            loaded += 1
            if gpu < args.gpu_ms and hold >= args.held_ms:
                held += 1
                verdict = "RETENU"
            elif gpu >= args.gpu_ms:
                verdict = "gpu saturé"
        lots = f"{mode[0]}/{mode[3] / mode[2]:.1f}" if mode and mode[2] else "-"
        print(f"{frame:5d}  {therm:5d}  {ft:9.2f}  {sub:10.2f}  {gpu:7.2f}  {cbs:7.1f}  {busy:10.2f}  {starved:6.2f}  {hold:6.2f}  {pps:5.1f}  {lots:>5}  {verdict}")

    prev = (0, 0, 0.0)
    for acquires, count, ms in sleeps:
        n = count - prev[1]
        if n > 0:
            print(f"sommeils sur barrière GPU jusqu'à l'acquisition {acquires} : {n}, {(ms - prev[2]) / n:.2f} ms chacun, "
                  f"{(ms - prev[2]) / (acquires - prev[0]):.2f} ms par image")
        prev = (acquires, count, ms)
    for t in trials:
        print("essai sur l'appareil :", t)

    share = held / loaded if loaded else 0.0
    print(f"fenêtres chargées (image p50 >= {args.frame_ms} ms) : {loaded}, retenues : {held} ({share:.0%}), seuil {args.max_share:.0%}")
    if loaded and share > args.max_share:
        print("ÉCHEC : le GPU attend du travail déjà soumis alors qu'il n'est pas saturé")
        return 1
    print("OK" if loaded else "OK (aucune fenêtre chargée à juger)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
