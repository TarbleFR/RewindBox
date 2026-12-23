---
name: build-ipa
description: "Préparer, compiler et livrer une IPA privée uniquement sur demande explicite, via la recette standard."
argument-hint: "[composants ou source à livrer]"
disable-model-invocation: true
---

# Livraison IPA privée

Mission : $ARGUMENTS

- Une invocation manuelle de ce skill pour une livraison explicite autorise la préparation/compilation privée demandée ; un audit ou une question sur une IPA n'autorise aucun déclenchement. Respecter tout ordre de différer la compilation.
- Lire `AGENTS.md`, la dernière livraison et sections utiles dans `docs/AI_TASK_BOARD.md`, puis les sections 1 à 3 de `docs/standard-delivery-recipe.md` et le manifeste courant. Vérifier les reçus, la source exacte, HEAD distant, changements concurrents et runs existants.
- Utiliser exclusivement la recette standard sur `Claude` dans le dépôt officiel. Compiler uniquement les composants modifiés et demandés ; réutiliser les autres avec provenance et empreintes authentifiées. Suivre un producteur/run correspondant existant plutôt que le dupliquer.
- Préserver les protections de dépôt/fork, ABI, signatures, configuration, empreintes et contrôles de structure. Respecter le mode build-smoke MeloNX et les groupes Flutter/natifs not-run prévus ; aucun nouveau test ni suite automatique. Ne pas ajouter de workflow ad hoc.
- Vérifier l'IPA finale, identité/source, artefact et reçu de la tentative exacte, transport chiffré et accès privé. Ne jamais publier de release ni exposer de clé ou IPA de test en clair. Ne fournir que les liens réellement vérifiés.
- Livrer dès que l'artefact demandé est vérifié ; sinon signaler le run exact et le blocage, sans prétendre qu'une compilation est livrée. Une IPA compilée ne prouve pas une validation physique. Arrêter au résultat demandé.
