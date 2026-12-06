# Beetle PSX HW — contrôles de justesse hôte

Les programmes PS1 de test générés localement, le frontal libretro et les compteurs Vulkan sont conservés pour les tests différentiels de rendu et d'audio. Lavapipe et la modélisation de remise Vulkan → Metal ne reproduisent pas le GPU Apple. Les valeurs d'octets de remise modélisées et les compteurs de travail ne sont pas des durées A18 Pro.

- `suite.sh CORE RUNDIR WLDIR` lance les charges de test ×1, ×4, ×16.
- `work_counters.py summary RUN_DIR` expose les compteurs sans projection.
- `compare_fidelity.py BASE CAND` contrôle les images RGB, le son, les échantillons et la mémoire du scénario hôte. Aucun score de performance.
- `host_model.py` fournit uniquement les paramètres de simulation du frontal de test ; il ne valide pas Metal.
- Ce banc est réservé aux contrôles de justesse et aux mesures directes de son environnement hôte. Appliquer [AGENTS.md §6](../../AGENTS.md#6-optimisations-directes--preuve-sur-appareil) ; aucune extrapolation de FPS.

L'ancien modèle de projection n'est plus exécutable depuis la branche active. Sa documentation historique reste dans Git (commit `d8ee1e6d3a663b8ef46f6a85bfaf5498814106ff`). Ne pas restaurer l'ancien score.
