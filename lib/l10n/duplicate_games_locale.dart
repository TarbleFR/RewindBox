import 'package:flutter/widgets.dart';

/// Texts for Settings › General › "Remove Duplicate Games" in RewindBox's
/// twelve supported languages.
abstract final class DuplicateGamesLocale {
  static const settingTitle = 'settingTitle';
  static const settingSubtitle = 'settingSubtitle';
  static const screenTitle = 'screenTitle';
  static const scanning = 'scanning';
  static const rescan = 'rescan';
  static const noDuplicatesTitle = 'noDuplicatesTitle';
  static const noDuplicatesBody = 'noDuplicatesBody';
  static const summary = 'summary';
  static const summaryWithSize = 'summaryWithSize';
  static const allSystems = 'allSystems';
  static const selectAll = 'selectAll';
  static const deselectAll = 'deselectAll';
  static const keptBadge = 'keptBadge';
  static const keepThisCopy = 'keepThisCopy';
  static const favoriteBadge = 'favoriteBadge';
  static const playedBadge = 'playedBadge';
  static const reasonSameHash = 'reasonSameHash';
  static const reasonSameTitleId = 'reasonSameTitleId';
  static const reasonSameFile = 'reasonSameFile';
  static const reasonSameTitle = 'reasonSameTitle';
  static const deleteAction = 'deleteAction';
  static const deleteActionWithSize = 'deleteActionWithSize';
  static const confirmTitle = 'confirmTitle';
  static const confirmBody = 'confirmBody';
  static const confirmBodyWithSize = 'confirmBodyWithSize';
  static const confirmButton = 'confirmButton';
  static const deletingProgress = 'deletingProgress';
  static const doneSummary = 'doneSummary';
  static const doneSummaryWithSize = 'doneSummaryWithSize';
  static const doneWithErrors = 'doneWithErrors';
  static const scanFailed = 'scanFailed';
  static const safetyHint = 'safetyHint';

  static const Map<String, Map<String, String>> values = {
    'en': {
      settingTitle: 'Remove Duplicate Games',
      settingSubtitle: 'Find and delete duplicate ROMs in one step (saves kept)',
      screenTitle: 'Duplicate Games',
      scanning: 'Scanning library for duplicates…',
      rescan: 'Rescan',
      noDuplicatesTitle: 'No duplicate games found',
      noDuplicatesBody:
          'Your library has no duplicate copies across your systems.',
      summary: '{groups} duplicate group(s) · {selected} copy(ies) selected',
      summaryWithSize:
          '{groups} duplicate group(s) · {selected} selected ({size})',
      allSystems: 'All systems',
      selectAll: 'Select all',
      deselectAll: 'Deselect all',
      keptBadge: 'Kept',
      keepThisCopy: 'Keep',
      favoriteBadge: 'Favorite',
      playedBadge: 'Played',
      reasonSameHash: 'Identical ROM hash',
      reasonSameTitleId: 'Same game ID',
      reasonSameFile: 'Same filename',
      reasonSameTitle: 'Same game title',
      deleteAction: 'Delete duplicates ({count})',
      deleteActionWithSize: 'Delete duplicates ({count} · {size})',
      confirmTitle: 'Delete duplicate games?',
      confirmBody:
          '{count} duplicate ROM file(s) will be permanently removed from disk. One copy per game and all your saves are kept. This cannot be undone.',
      confirmBodyWithSize:
          '{count} duplicate ROM file(s) ({size}) will be permanently removed from disk. One copy per game and all your saves are kept. This cannot be undone.',
      confirmButton: 'Delete permanently',
      deletingProgress: 'Deleting {done} / {total}…',
      doneSummary: '{count} duplicate(s) deleted.',
      doneSummaryWithSize: '{count} duplicate(s) deleted ({size} freed).',
      doneWithErrors:
          '{deleted} deleted, {failed} could not be removed.',
      scanFailed: 'Could not scan library: {error}',
      safetyHint:
          'At least one copy per game is always kept. Saves and multi-disc sets are protected.',
    },
    'fr': {
      settingTitle: 'Supprimer les jeux en double',
      settingSubtitle:
          'Détecte et supprime d’un coup les ROMs en double (sauvegardes conservées)',
      screenTitle: 'Jeux en double',
      scanning: 'Analyse de la bibliothèque à la recherche de doublons…',
      rescan: 'Réanalyser',
      noDuplicatesTitle: 'Aucun jeu en double détecté',
      noDuplicatesBody:
          'Votre bibliothèque ne contient aucun doublon sur vos consoles.',
      summary: '{groups} groupe(s) de doublons · {selected} copie(s) cochée(s)',
      summaryWithSize:
          '{groups} groupe(s) de doublons · {selected} cochée(s) ({size})',
      allSystems: 'Toutes les consoles',
      selectAll: 'Tout cocher',
      deselectAll: 'Tout décocher',
      keptBadge: 'Conservé',
      keepThisCopy: 'Garder',
      favoriteBadge: 'Favori',
      playedBadge: 'Joué',
      reasonSameHash: 'Empreinte ROM identique',
      reasonSameTitleId: 'Même identifiant',
      reasonSameFile: 'Même fichier / format différent',
      reasonSameTitle: 'Même titre',
      deleteAction: 'Supprimer les doublons ({count})',
      deleteActionWithSize: 'Supprimer les doublons ({count} · {size})',
      confirmTitle: 'Supprimer les jeux en double ?',
      confirmBody:
          '{count} fichier(s) ROM en double seront supprimés définitivement du stockage. Une copie par jeu et toutes vos sauvegardes sont conservées. Cette action est irréversible.',
      confirmBodyWithSize:
          '{count} fichier(s) ROM en double ({size}) seront supprimés définitivement du stockage. Une copie par jeu et toutes vos sauvegardes sont conservées. Cette action est irréversible.',
      confirmButton: 'Supprimer définitivement',
      deletingProgress: 'Suppression {done} / {total}…',
      doneSummary: '{count} doublon(s) supprimé(s).',
      doneSummaryWithSize: '{count} doublon(s) supprimé(s) ({size} libérés).',
      doneWithErrors:
          '{deleted} supprimé(s), {failed} n’ont pas pu être supprimés.',
      scanFailed: 'Impossible d’analyser la bibliothèque : {error}',
      safetyHint:
          'Au moins une copie par jeu est toujours conservée. Vos sauvegardes et jeux multi-disques sont protégés.',
    },
    'es': {
      settingTitle: 'Eliminar juegos duplicados',
      settingSubtitle:
          'Detecta y elimina ROMs duplicadas de una vez (conserva partidas)',
      screenTitle: 'Juegos duplicados',
      scanning: 'Analizando la biblioteca en busca de duplicados…',
      rescan: 'Volver a analizar',
      noDuplicatesTitle: 'No se encontraron juegos duplicados',
      noDuplicatesBody:
          'Tu biblioteca no tiene copias duplicadas en tus consolas.',
      summary: '{groups} grupo(s) · {selected} copia(s) seleccionada(s)',
      summaryWithSize:
          '{groups} grupo(s) · {selected} seleccionada(s) ({size})',
      allSystems: 'Todas las consolas',
      selectAll: 'Seleccionar todo',
      deselectAll: 'Deseleccionar todo',
      keptBadge: 'Conservado',
      keepThisCopy: 'Conservar',
      favoriteBadge: 'Favorito',
      playedBadge: 'Jugado',
      reasonSameHash: 'Hash ROM idéntico',
      reasonSameTitleId: 'Mismo ID de juego',
      reasonSameFile: 'Mismo nombre de archivo',
      reasonSameTitle: 'Mismo título',
      deleteAction: 'Eliminar duplicados ({count})',
      deleteActionWithSize: 'Eliminar duplicados ({count} · {size})',
      confirmTitle: '¿Eliminar juegos duplicados?',
      confirmBody:
          'Se eliminarán permanentemente {count} archivo(s) ROM duplicados del disco. Se conserva una copia por juego y todas tus partidas. Esta acción no se puede deshacer.',
      confirmBodyWithSize:
          'Se eliminarán permanentemente {count} archivo(s) ROM duplicados ({size}) del disco. Se conserva una copia por juego y todas tus partidas. Esta acción no se puede deshacer.',
      confirmButton: 'Eliminar permanentemente',
      deletingProgress: 'Eliminando {done} / {total}…',
      doneSummary: '{count} duplicado(s) eliminado(s).',
      doneSummaryWithSize:
          '{count} duplicado(s) eliminado(s) ({size} liberados).',
      doneWithErrors: '{deleted} eliminado(s), {failed} no se pudieron borrar.',
      scanFailed: 'No se pudo analizar la biblioteca: {error}',
      safetyHint:
          'Siempre se conserva al menos una copia por juego. Las partidas y juegos multidisco están protegidos.',
    },
    'de': {
      settingTitle: 'Doppelte Spiele entfernen',
      settingSubtitle:
          'Findet und löscht doppelte ROMs in einem Schritt (Spielstände bleiben erhalten)',
      screenTitle: 'Doppelte Spiele',
      scanning: 'Bibliothek wird auf Duplikate geprüft…',
      rescan: 'Neu prüfen',
      noDuplicatesTitle: 'Keine doppelten Spiele gefunden',
      noDuplicatesBody:
          'Deine Bibliothek enthält keine doppelten Einträge.',
      summary: '{groups} Gruppe(n) · {selected} Kopie(n) ausgewählt',
      summaryWithSize: '{groups} Gruppe(n) · {selected} ausgewählt ({size})',
      allSystems: 'Alle Systeme',
      selectAll: 'Alle auswählen',
      deselectAll: 'Alle abwählen',
      keptBadge: 'Behalten',
      keepThisCopy: 'Behalten',
      favoriteBadge: 'Favorit',
      playedBadge: 'Gespielt',
      reasonSameHash: 'Identischer ROM-Hash',
      reasonSameTitleId: 'Gleiche Spiel-ID',
      reasonSameFile: 'Gleicher Dateiname',
      reasonSameTitle: 'Gleicher Spieltitel',
      deleteAction: 'Duplikate löschen ({count})',
      deleteActionWithSize: 'Duplikate löschen ({count} · {size})',
      confirmTitle: 'Doppelte Spiele löschen?',
      confirmBody:
          '{count} doppelte ROM-Datei(en) werden dauerhaft gelöscht. Eine Kopie pro Spiel und alle Spielstände bleiben erhalten. Dies kann nicht rückgängig gemacht werden.',
      confirmBodyWithSize:
          '{count} doppelte ROM-Datei(en) ({size}) werden dauerhaft gelöscht. Eine Kopie pro Spiel und alle Spielstände bleiben erhalten. Dies kann nicht rückgängig gemacht werden.',
      confirmButton: 'Dauerhaft löschen',
      deletingProgress: 'Lösche {done} / {total}…',
      doneSummary: '{count} Duplikat(e) gelöscht.',
      doneSummaryWithSize: '{count} Duplikat(e) gelöscht ({size} frei).',
      doneWithErrors:
          '{deleted} gelöscht, {failed} konnten nicht entfernt werden.',
      scanFailed: 'Bibliothek konnte nicht geprüft werden: {error}',
      safetyHint:
          'Mindestens eine Kopie pro Spiel wird immer behalten. Spielstände und Mehrdisc-Spiele sind geschützt.',
    },
    'it': {
      settingTitle: 'Rimuovi giochi duplicati',
      settingSubtitle:
          'Trova ed elimina le ROM duplicate in un solo passaggio (salvataggi conservati)',
      screenTitle: 'Giochi duplicati',
      scanning: 'Analisi della libreria per i duplicati…',
      rescan: 'Rianalizza',
      noDuplicatesTitle: 'Nessun gioco duplicato trovato',
      noDuplicatesBody:
          'La tua libreria non contiene copie duplicate sulle tue console.',
      summary: '{groups} gruppo/i · {selected} copia/e selezionata/e',
      summaryWithSize: '{groups} gruppo/i · {selected} selezionata/e ({size})',
      allSystems: 'Tutti i sistemi',
      selectAll: 'Seleziona tutto',
      deselectAll: 'Deseleziona tutto',
      keptBadge: 'Conservato',
      keepThisCopy: 'Conserva',
      favoriteBadge: 'Preferito',
      playedBadge: 'Giocato',
      reasonSameHash: 'Hash ROM identico',
      reasonSameTitleId: 'Stesso ID gioco',
      reasonSameFile: 'Stesso nome file',
      reasonSameTitle: 'Stesso titolo',
      deleteAction: 'Elimina duplicati ({count})',
      deleteActionWithSize: 'Elimina duplicati ({count} · {size})',
      confirmTitle: 'Eliminare i giochi duplicati?',
      confirmBody:
          '{count} file ROM duplicati verranno eliminati definitivamente. Una copia per gioco e tutti i salvataggi saranno conservati. Azione irreversibile.',
      confirmBodyWithSize:
          '{count} file ROM duplicati ({size}) verranno eliminati definitivamente. Una copia per gioco e tutti i salvataggi saranno conservati. Azione irreversibile.',
      confirmButton: 'Elimina definitivamente',
      deletingProgress: 'Eliminazione {done} / {total}…',
      doneSummary: '{count} duplicato/i eliminato/i.',
      doneSummaryWithSize:
          '{count} duplicato/i eliminato/i ({size} liberati).',
      doneWithErrors: '{deleted} eliminati, {failed} non eliminabili.',
      scanFailed: 'Impossibile analizzare la libreria: {error}',
      safetyHint:
          'Almeno una copia per gioco viene sempre conservata. Salvataggi e giochi multi-disco sono protetti.',
    },
    'pt': {
      settingTitle: 'Remover jogos duplicados',
      settingSubtitle:
          'Encontra e exclui ROMs duplicadas de uma vez (saves preservados)',
      screenTitle: 'Jogos duplicados',
      scanning: 'Analisando a biblioteca em busca de duplicados…',
      rescan: 'Analisar novamente',
      noDuplicatesTitle: 'Nenhum jogo duplicado encontrado',
      noDuplicatesBody:
          'Sua biblioteca não possui cópias duplicadas nos seus consoles.',
      summary: '{groups} grupo(s) · {selected} cópia(s) selecionada(s)',
      summaryWithSize:
          '{groups} grupo(s) · {selected} selecionada(s) ({size})',
      allSystems: 'Todos os sistemas',
      selectAll: 'Selecionar tudo',
      deselectAll: 'Desmarcar tudo',
      keptBadge: 'Mantido',
      keepThisCopy: 'Manter',
      favoriteBadge: 'Favorito',
      playedBadge: 'Jogado',
      reasonSameHash: 'Hash ROM idêntico',
      reasonSameTitleId: 'Mesmo ID do jogo',
      reasonSameFile: 'Mesmo nome de arquivo',
      reasonSameTitle: 'Mesmo título',
      deleteAction: 'Excluir duplicados ({count})',
      deleteActionWithSize: 'Excluir duplicados ({count} · {size})',
      confirmTitle: 'Excluir jogos duplicados?',
      confirmBody:
          '{count} arquivo(s) ROM duplicados serão excluídos permanentemente. Uma cópia por jogo e todos os saves serão mantidos. Esta ação não pode ser desfeita.',
      confirmBodyWithSize:
          '{count} arquivo(s) ROM duplicados ({size}) serão excluídos permanentemente. Uma cópia por jogo e todos os saves serão mantidos. Esta ação não pode ser desfeita.',
      confirmButton: 'Excluir permanentemente',
      deletingProgress: 'Excluindo {done} / {total}…',
      doneSummary: '{count} duplicado(s) excluído(s).',
      doneSummaryWithSize:
          '{count} duplicado(s) excluído(s) ({size} liberados).',
      doneWithErrors: '{deleted} excluído(s), {failed} falharam.',
      scanFailed: 'Não foi possível analisar a biblioteca: {error}',
      safetyHint:
          'Pelo menos uma cópia por jogo é sempre mantida. Saves e jogos multi-disco são protegidos.',
    },
    'ru': {
      settingTitle: 'Удалить дубликаты игр',
      settingSubtitle:
          'Находит и удаляет дубликаты ROM за один раз (сохранения не затрагиваются)',
      screenTitle: 'Дубликаты игр',
      scanning: 'Поиск дубликатов в библиотеке…',
      rescan: 'Проверить снова',
      noDuplicatesTitle: 'Дубликаты игр не найдены',
      noDuplicatesBody: 'В вашей библиотеке нет повторяющихся игр.',
      summary: '{groups} групп(ы) · выбрано {selected}',
      summaryWithSize: '{groups} групп(ы) · выбрано {selected} ({size})',
      allSystems: 'Все системы',
      selectAll: 'Выбрать все',
      deselectAll: 'Снять выбор',
      keptBadge: 'Остаётся',
      keepThisCopy: 'Оставить',
      favoriteBadge: 'Избранное',
      playedBadge: 'Запускалась',
      reasonSameHash: 'Одинаковый хэш ROM',
      reasonSameTitleId: 'Одинаковый ID игры',
      reasonSameFile: 'Одинаковое имя файла',
      reasonSameTitle: 'Одинаковое название',
      deleteAction: 'Удалить дубликаты ({count})',
      deleteActionWithSize: 'Удалить дубликаты ({count} · {size})',
      confirmTitle: 'Удалить дубликаты игр?',
      confirmBody:
          '{count} дублирующихся ROM-файлов будут удалены навсегда. По одной копии каждой игры и все сохранения останутся. Это действие необратимо.',
      confirmBodyWithSize:
          '{count} дублирующихся ROM-файлов ({size}) будут удалены навсегда. По одной копии каждой игры и все сохранения останутся. Это действие необратимо.',
      confirmButton: 'Удалить навсегда',
      deletingProgress: 'Удаление {done} / {total}…',
      doneSummary: 'Удалено дубликатов: {count}.',
      doneSummaryWithSize: 'Удалено дубликатов: {count} (освобождено {size}).',
      doneWithErrors: 'Удалено: {deleted}, ошибок: {failed}.',
      scanFailed: 'Не удалось проверить библиотеку: {error}',
      safetyHint:
          'Для каждой игры всегда остаётся минимум одна копия. Сохранения и многодисковые игры защищены.',
    },
    'zh': {
      settingTitle: '删除重复游戏',
      settingSubtitle: '一次性查找并删除重复 ROM（保留存档）',
      screenTitle: '重复游戏',
      scanning: '正在扫描游戏库中的重复项…',
      rescan: '重新扫描',
      noDuplicatesTitle: '未发现重复游戏',
      noDuplicatesBody: '你的游戏库中没有任何重复副本。',
      summary: '{groups} 组重复 · 已选 {selected} 项',
      summaryWithSize: '{groups} 组重复 · 已选 {selected} 项（{size}）',
      allSystems: '全部平台',
      selectAll: '全选',
      deselectAll: '取消全选',
      keptBadge: '保留',
      keepThisCopy: '保留此项',
      favoriteBadge: '收藏',
      playedBadge: '已游玩',
      reasonSameHash: 'ROM 校验值相同',
      reasonSameTitleId: '游戏 ID 相同',
      reasonSameFile: '文件名相同',
      reasonSameTitle: '游戏标题相同',
      deleteAction: '删除重复项（{count}）',
      deleteActionWithSize: '删除重复项（{count} · {size}）',
      confirmTitle: '确认删除重复游戏？',
      confirmBody:
          '将永久删除 {count} 个重复的 ROM 文件。每个游戏至少保留一份副本，且所有存档不受影响。此操作无法撤销。',
      confirmBodyWithSize:
          '将永久删除 {count} 个重复的 ROM 文件（{size}）。每个游戏至少保留一份副本，且所有存档不受影响。此操作无法撤销。',
      confirmButton: '永久删除',
      deletingProgress: '正在删除 {done} / {total}…',
      doneSummary: '已删除 {count} 个重复项。',
      doneSummaryWithSize: '已删除 {count} 个重复项（释放 {size}）。',
      doneWithErrors: '已删除 {deleted} 个，{failed} 个删除失败。',
      scanFailed: '无法扫描游戏库：{error}',
      safetyHint: '每款游戏始终至少保留一份副本。存档和多碟游戏受保护。',
    },
    'zh_Hant': {
      settingTitle: '刪除重複遊戲',
      settingSubtitle: '一次尋找並刪除重複 ROM（保留存檔）',
      screenTitle: '重複遊戲',
      scanning: '正在掃描遊戲庫中的重複項目…',
      rescan: '重新掃描',
      noDuplicatesTitle: '未發現重複遊戲',
      noDuplicatesBody: '你的遊戲庫中沒有任何重複副本。',
      summary: '{groups} 組重複 · 已選 {selected} 項',
      summaryWithSize: '{groups} 組重複 · 已選 {selected} 項（{size}）',
      allSystems: '全部平台',
      selectAll: '全選',
      deselectAll: '取消全選',
      keptBadge: '保留',
      keepThisCopy: '保留此項',
      favoriteBadge: '最愛',
      playedBadge: '曾遊玩',
      reasonSameHash: 'ROM 雜湊相同',
      reasonSameTitleId: '遊戲 ID 相同',
      reasonSameFile: '檔案名稱相同',
      reasonSameTitle: '遊戲標題相同',
      deleteAction: '刪除重複項目（{count}）',
      deleteActionWithSize: '刪除重複項目（{count} · {size}）',
      confirmTitle: '確認刪除重複遊戲？',
      confirmBody:
          '將永久刪除 {count} 個重複的 ROM 檔案。每款遊戲至少保留一份副本，且所有存檔不受影響。此操作無法復原。',
      confirmBodyWithSize:
          '將永久刪除 {count} 個重複的 ROM 檔案（{size}）。每款遊戲至少保留一份副本，且所有存檔不受影響。此操作無法復原。',
      confirmButton: '永久刪除',
      deletingProgress: '正在刪除 {done} / {total}…',
      doneSummary: '已刪除 {count} 個重複項目。',
      doneSummaryWithSize: '已刪除 {count} 個重複項目（釋放 {size}）。',
      doneWithErrors: '已刪除 {deleted} 個，{failed} 個刪除失敗。',
      scanFailed: '無法掃描遊戲庫：{error}',
      safetyHint: '每款遊戲始終至少保留一份副本。存檔與多片遊戲皆受保護。',
    },
    'ja': {
      settingTitle: '重複ゲームを削除',
      settingSubtitle: '重複している ROM をまとめて検出・削除（セーブは保持）',
      screenTitle: '重複ゲーム',
      scanning: 'ライブラリの重複を検索中…',
      rescan: '再スキャン',
      noDuplicatesTitle: '重複ゲームは見つかりませんでした',
      noDuplicatesBody: 'ライブラリ内に重複するコピーはありません。',
      summary: '{groups} グループ · {selected} 件選択',
      summaryWithSize: '{groups} グループ · {selected} 件選択（{size}）',
      allSystems: 'すべての機種',
      selectAll: 'すべて選択',
      deselectAll: '選択解除',
      keptBadge: '保持',
      keepThisCopy: '残す',
      favoriteBadge: 'お気に入り',
      playedBadge: 'プレイ済み',
      reasonSameHash: '同一 ROM ハッシュ',
      reasonSameTitleId: '同一ゲーム ID',
      reasonSameFile: '同一ファイル名',
      reasonSameTitle: '同一タイトル',
      deleteAction: '重複を削除（{count}）',
      deleteActionWithSize: '重複を削除（{count} · {size}）',
      confirmTitle: '重複ゲームを削除しますか？',
      confirmBody:
          '{count} 件の重複 ROM ファイルを完全に削除します。各ゲームにつき 1 つと、すべてのセーブデータは保持されます。この操作は取り消せません。',
      confirmBodyWithSize:
          '{count} 件の重複 ROM ファイル（{size}）を完全に削除します。各ゲームにつき 1 つと、すべてのセーブデータは保持されます。この操作は取り消せません。',
      confirmButton: '完全に削除',
      deletingProgress: '削除中 {done} / {total}…',
      doneSummary: '{count} 件の重複を削除しました。',
      doneSummaryWithSize: '{count} 件の重複を削除しました（{size} 解放）。',
      doneWithErrors: '{deleted} 件削除、{failed} 件は削除できませんでした。',
      scanFailed: 'ライブラリをスキャンできませんでした：{error}',
      safetyHint:
          '各ゲームは必ず 1 つ残ります。セーブデータやマルチディスク作品は保護されます。',
    },
    'ko': {
      settingTitle: '중복 게임 삭제',
      settingSubtitle: '중복된 ROM을 한 번에 찾아 삭제합니다(세이브 유지)',
      screenTitle: '중복 게임',
      scanning: '라이브러리에서 중복 항목 검색 중…',
      rescan: '다시 검색',
      noDuplicatesTitle: '중복 게임이 없습니다',
      noDuplicatesBody: '라이브러리에 중복된 복사본이 없습니다.',
      summary: '{groups}개 그룹 · {selected}개 선택됨',
      summaryWithSize: '{groups}개 그룹 · {selected}개 선택됨 ({size})',
      allSystems: '모든 기기',
      selectAll: '모두 선택',
      deselectAll: '선택 해제',
      keptBadge: '보관',
      keepThisCopy: '보관',
      favoriteBadge: '즐겨찾기',
      playedBadge: '플레이함',
      reasonSameHash: '동일 ROM 해시',
      reasonSameTitleId: '동일 게임 ID',
      reasonSameFile: '동일 파일명',
      reasonSameTitle: '동일 제목',
      deleteAction: '중복 삭제 ({count})',
      deleteActionWithSize: '중복 삭제 ({count} · {size})',
      confirmTitle: '중복 게임을 삭제할까요?',
      confirmBody:
          '중복 ROM 파일 {count}개가 영구적으로 삭제됩니다. 게임당 1개의 복사본과 모든 세이브는 유지됩니다. 이 작업은 되돌릴 수 없습니다.',
      confirmBodyWithSize:
          '중복 ROM 파일 {count}개({size})가 영구적으로 삭제됩니다. 게임당 1개의 복사본과 모든 세이브는 유지됩니다. 이 작업은 되돌릴 수 없습니다.',
      confirmButton: '영구 삭제',
      deletingProgress: '삭제 중 {done} / {total}…',
      doneSummary: '중복 {count}개를 삭제했습니다.',
      doneSummaryWithSize: '중복 {count}개를 삭제했습니다({size} 확보).',
      doneWithErrors: '{deleted}개 삭제됨, {failed}개 삭제 실패.',
      scanFailed: '라이브러리를 검색할 수 없습니다: {error}',
      safetyHint:
          '각 게임당 최소 1개의 복사본은 항상 유지됩니다. 세이브와 멀티디스크 게임은 보호됩니다.',
    },
    'id': {
      settingTitle: 'Hapus Game Duplikat',
      settingSubtitle:
          'Temukan dan hapus ROM duplikat sekaligus (simpanan aman)',
      screenTitle: 'Game Duplikat',
      scanning: 'Memindai perpustakaan untuk duplikat…',
      rescan: 'Pindai ulang',
      noDuplicatesTitle: 'Tidak ada game duplikat',
      noDuplicatesBody:
          'Perpustakaan Anda tidak memiliki salinan duplikat di konsol mana pun.',
      summary: '{groups} grup duplikat · {selected} dipilih',
      summaryWithSize: '{groups} grup duplikat · {selected} dipilih ({size})',
      allSystems: 'Semua sistem',
      selectAll: 'Pilih semua',
      deselectAll: 'Batal pilih',
      keptBadge: 'Disimpan',
      keepThisCopy: 'Simpan',
      favoriteBadge: 'Favorit',
      playedBadge: 'Dimainkan',
      reasonSameHash: 'Hash ROM identik',
      reasonSameTitleId: 'ID game sama',
      reasonSameFile: 'Nama file sama',
      reasonSameTitle: 'Judul game sama',
      deleteAction: 'Hapus duplikat ({count})',
      deleteActionWithSize: 'Hapus duplikat ({count} · {size})',
      confirmTitle: 'Hapus game duplikat?',
      confirmBody:
          '{count} file ROM duplikat akan dihapus permanen dari penyimpanan. Satu salinan per game dan semua save Anda tetap aman. Tindakan ini tidak dapat dibatalkan.',
      confirmBodyWithSize:
          '{count} file ROM duplikat ({size}) akan dihapus permanen dari penyimpanan. Satu salinan per game dan semua save Anda tetap aman. Tindakan ini tidak dapat dibatalkan.',
      confirmButton: 'Hapus permanen',
      deletingProgress: 'Menghapus {done} / {total}…',
      doneSummary: '{count} duplikat dihapus.',
      doneSummaryWithSize: '{count} duplikat dihapus ({size} dibebaskan).',
      doneWithErrors: '{deleted} dihapus, {failed} gagal dihapus.',
      scanFailed: 'Tidak dapat memindai perpustakaan: {error}',
      safetyHint:
          'Setidaknya satu salinan per game selalu disimpan. Save dan game multi-disc terlindungi.',
    },
  };

  static String codeFor(Locale locale) {
    var code = locale.languageCode;
    if (code == 'zh_Hant') return 'zh_Hant';
    if (code == 'zh') {
      final script = locale.scriptCode?.toLowerCase();
      final country = locale.countryCode?.toUpperCase();
      if (script == 'hant' ||
          country == 'TW' ||
          country == 'HK' ||
          country == 'MO') {
        code = 'zh_Hant';
      }
    }
    return values.containsKey(code) ? code : 'en';
  }

  static String forLocale(Locale locale, String key) =>
      values[codeFor(locale)]?[key] ?? values['en']![key] ?? key;

  static String text(BuildContext context, String key) => forLocale(
    Localizations.maybeLocaleOf(context) ?? const Locale('en'),
    key,
  );

  static String format(
    BuildContext context,
    String key,
    Map<String, Object?> parameters,
  ) {
    var value = text(context, key);
    for (final entry in parameters.entries) {
      value = value.replaceAll('{${entry.key}}', entry.value?.toString() ?? '');
    }
    return value;
  }
}
