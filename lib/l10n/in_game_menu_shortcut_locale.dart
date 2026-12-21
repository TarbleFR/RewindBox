import 'package:flutter/widgets.dart';

/// Texts for Settings › Tools › "In-Game Menu Shortcut" in RewindBox's twelve
/// supported languages.
abstract final class InGameMenuShortcutLocale {
  static const settingTitle = 'settingTitle';
  static const settingSubtitle = 'settingSubtitle';
  static const settingSubtitleWithCurrent = 'settingSubtitleWithCurrent';
  static const screenTitle = 'screenTitle';
  static const activeTitle = 'activeTitle';
  static const activeHint = 'activeHint';
  static const orHomeSuffix = 'orHomeSuffix';
  static const allowHomeTitle = 'allowHomeTitle';
  static const allowHomeSubtitle = 'allowHomeSubtitle';
  static const presetsTitle = 'presetsTitle';
  static const defaultBadge = 'defaultBadge';
  static const customTitle = 'customTitle';
  static const customSubtitle = 'customSubtitle';
  static const customHintCount = 'customHintCount';
  static const applyCustom = 'applyCustom';
  static const resetDefault = 'resetDefault';
  static const savedNotice = 'savedNotice';
  static const resetNotice = 'resetNotice';
  static const presetSelectStart = 'presetSelectStart';
  static const presetL3R3 = 'presetL3R3';
  static const presetL1R1Start = 'presetL1R1Start';
  static const presetL1R1Select = 'presetL1R1Select';
  static const presetL2R2Start = 'presetL2R2Start';
  static const presetL1R1L3R3 = 'presetL1R1L3R3';
  static const presetDownL1R1Y = 'presetDownL1R1Y';
  static const presetHomeOnly = 'presetHomeOnly';
  static const btnHome = 'btnHome';
  static const btnSelect = 'btnSelect';
  static const btnStart = 'btnStart';
  static const btnDpadUp = 'btnDpadUp';
  static const btnDpadDown = 'btnDpadDown';
  static const btnDpadLeft = 'btnDpadLeft';
  static const btnDpadRight = 'btnDpadRight';

  static const Map<String, Map<String, String>> values = {
    'en': {
      settingTitle: 'In-Game Menu Shortcut',
      settingSubtitle:
          'Choose the controller button combination to open the in-game menu',
      settingSubtitleWithCurrent:
          'Current: {combo} — Choose the controller combination for in-game menus',
      screenTitle: 'In-Game Menu Shortcut',
      activeTitle: 'Active combination',
      activeHint:
          'Applies to all iOS emulators (Libretro, PS1, DS, 3DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 & 2).',
      orHomeSuffix: 'or Home',
      allowHomeTitle: 'Also allow Home button',
      allowHomeSubtitle:
          'Keep PS / Xbox / Guide button active alongside your combination',
      presetsTitle: 'Quick presets',
      defaultBadge: 'Default',
      customTitle: 'Custom combination',
      customSubtitle:
          'Pick between 2 and 4 controller buttons to press together',
      customHintCount: 'Select between 2 and 4 buttons ({count}/4)',
      applyCustom: 'Apply combination',
      resetDefault: 'Reset to default',
      savedNotice: 'In-game menu shortcut updated: {combo}',
      resetNotice: 'Shortcut reset to default.',
      presetSelectStart: 'Select + Start',
      presetL3R3: 'L3 + R3',
      presetL1R1Start: 'L1 + R1 + Start',
      presetL1R1Select: 'L1 + R1 + Select',
      presetL2R2Start: 'L2 + R2 + Start',
      presetL1R1L3R3: 'L1 + R1 + L3 + R3',
      presetDownL1R1Y: 'Down + L1 + R1 + Y',
      presetHomeOnly: 'Home button only',
      btnHome: 'Home',
      btnSelect: 'Select',
      btnStart: 'Start',
      btnDpadUp: 'Up',
      btnDpadDown: 'Down',
      btnDpadLeft: 'Left',
      btnDpadRight: 'Right',
    },
    'fr': {
      settingTitle: 'Raccourci du menu en jeu',
      settingSubtitle:
          'Choisir la combinaison de touches manette pour ouvrir les menus en jeu',
      settingSubtitleWithCurrent:
          'Actuel : {combo} — Modifier la combinaison manette des menus en jeu',
      screenTitle: 'Raccourci du menu en jeu',
      activeTitle: 'Combinaison active',
      activeHint:
          'S’applique à tous les émulateurs iOS (Libretro, PS1, DS, 3DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 & 2).',
      orHomeSuffix: 'ou Home',
      allowHomeTitle: 'Autoriser aussi le bouton Home',
      allowHomeSubtitle:
          'Garde le bouton PS / Xbox / Guide actif en plus de votre combinaison',
      presetsTitle: 'Combinaisons rapides',
      defaultBadge: 'Par défaut',
      customTitle: 'Combinaison personnalisée',
      customSubtitle:
          'Choisissez entre 2 et 4 touches de manette à appuyer ensemble',
      customHintCount: 'Sélectionnez entre 2 et 4 touches ({count}/4)',
      applyCustom: 'Appliquer la combinaison',
      resetDefault: 'Réinitialiser par défaut',
      savedNotice: 'Raccourci du menu en jeu enregistré : {combo}',
      resetNotice: 'Raccourci réinitialisé par défaut.',
      presetSelectStart: 'Select + Start',
      presetL3R3: 'L3 + R3',
      presetL1R1Start: 'L1 + R1 + Start',
      presetL1R1Select: 'L1 + R1 + Select',
      presetL2R2Start: 'L2 + R2 + Start',
      presetL1R1L3R3: 'L1 + R1 + L3 + R3',
      presetDownL1R1Y: 'Bas + L1 + R1 + Y',
      presetHomeOnly: 'Bouton Home uniquement',
      btnHome: 'Home',
      btnSelect: 'Select',
      btnStart: 'Start',
      btnDpadUp: 'Haut',
      btnDpadDown: 'Bas',
      btnDpadLeft: 'Gauche',
      btnDpadRight: 'Droite',
    },
    'de': {
      settingTitle: 'In-Game-Menü-Tastenkürzel',
      settingSubtitle:
          'Controller-Tastenkombination zum Öffnen des In-Game-Menüs festlegen',
      settingSubtitleWithCurrent:
          'Aktiv: {combo} — Controller-Kombination für In-Game-Menüs ändern',
      screenTitle: 'In-Game-Menü-Tastenkürzel',
      activeTitle: 'Aktive Kombination',
      activeHint:
          'Gilt für alle iOS-Emulatoren (Libretro, PS1, DS, 3DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 & 2).',
      orHomeSuffix: 'oder Home',
      allowHomeTitle: 'Home-Taste zusätzlich erlauben',
      allowHomeSubtitle:
          'PS-/Xbox-/Guide-Taste zusätzlich zur Kombination aktiv lassen',
      presetsTitle: 'Schnellvorlagen',
      defaultBadge: 'Standard',
      customTitle: 'Eigene Kombination',
      customSubtitle: 'Wähle 2 bis 4 Controller-Tasten zum gleichzeitigen Drücken',
      customHintCount: '2 bis 4 Tasten wählen ({count}/4)',
      applyCustom: 'Kombination anwenden',
      resetDefault: 'Auf Standard zurücksetzen',
      savedNotice: 'Menü-Tastenkürzel gespeichert: {combo}',
      resetNotice: 'Tastenkürzel auf Standard zurückgesetzt.',
      presetSelectStart: 'Select + Start',
      presetL3R3: 'L3 + R3',
      presetL1R1Start: 'L1 + R1 + Start',
      presetL1R1Select: 'L1 + R1 + Select',
      presetL2R2Start: 'L2 + R2 + Start',
      presetL1R1L3R3: 'L1 + R1 + L3 + R3',
      presetDownL1R1Y: 'Unten + L1 + R1 + Y',
      presetHomeOnly: 'Nur Home-Taste',
      btnHome: 'Home',
      btnSelect: 'Select',
      btnStart: 'Start',
      btnDpadUp: 'Hoch',
      btnDpadDown: 'Unten',
      btnDpadLeft: 'Links',
      btnDpadRight: 'Rechts',
    },
    'es': {
      settingTitle: 'Atajo del menú en juego',
      settingSubtitle:
          'Elige la combinación de botones del mando para abrir el menú en juego',
      settingSubtitleWithCurrent:
          'Actual: {combo} — Cambia la combinación del mando para los menús en juego',
      screenTitle: 'Atajo del menú en juego',
      activeTitle: 'Combinación activa',
      activeHint:
          'Se aplica a todos los emuladores de iOS (Libretro, PS1, DS, 3DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 y 2).',
      orHomeSuffix: 'o Home',
      allowHomeTitle: 'Permitir también el botón Home',
      allowHomeSubtitle:
          'Mantén activo el botón PS / Xbox / Guía junto con tu combinación',
      presetsTitle: 'Combinaciones rápidas',
      defaultBadge: 'Predeterminado',
      customTitle: 'Combinación personalizada',
      customSubtitle: 'Elige entre 2 y 4 botones del mando para pulsar a la vez',
      customHintCount: 'Selecciona entre 2 y 4 botones ({count}/4)',
      applyCustom: 'Aplicar combinación',
      resetDefault: 'Restablecer por defecto',
      savedNotice: 'Atajo del menú guardado: {combo}',
      resetNotice: 'Atajo restablecido por defecto.',
      presetSelectStart: 'Select + Start',
      presetL3R3: 'L3 + R3',
      presetL1R1Start: 'L1 + R1 + Start',
      presetL1R1Select: 'L1 + R1 + Select',
      presetL2R2Start: 'L2 + R2 + Start',
      presetL1R1L3R3: 'L1 + R1 + L3 + R3',
      presetDownL1R1Y: 'Abajo + L1 + R1 + Y',
      presetHomeOnly: 'Solo botón Home',
      btnHome: 'Home',
      btnSelect: 'Select',
      btnStart: 'Start',
      btnDpadUp: 'Arriba',
      btnDpadDown: 'Abajo',
      btnDpadLeft: 'Izquierda',
      btnDpadRight: 'Derecha',
    },
    'it': {
      settingTitle: 'Scorciatoia menu in gioco',
      settingSubtitle:
          'Scegli la combinazione di tasti del controller per aprire il menu in gioco',
      settingSubtitleWithCurrent:
          'Attuale: {combo} — Modifica la combinazione del controller per i menu in gioco',
      screenTitle: 'Scorciatoia menu in gioco',
      activeTitle: 'Combinazione attiva',
      activeHint:
          'Valida per tutti gli emulatori iOS (Libretro, PS1, DS, 3DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 e 2).',
      orHomeSuffix: 'o Home',
      allowHomeTitle: 'Consenti anche il tasto Home',
      allowHomeSubtitle:
          'Mantieni attivo il tasto PS / Xbox / Guida insieme alla combinazione',
      presetsTitle: 'Preimpostazioni rapide',
      defaultBadge: 'Predefinito',
      customTitle: 'Combinazione personalizzata',
      customSubtitle: 'Scegli da 2 a 4 tasti del controller da premere insieme',
      customHintCount: 'Seleziona da 2 a 4 tasti ({count}/4)',
      applyCustom: 'Applica combinazione',
      resetDefault: 'Ripristina predefinito',
      savedNotice: 'Scorciatoia salvata: {combo}',
      resetNotice: 'Scorciatoia ripristinata.',
      presetSelectStart: 'Select + Start',
      presetL3R3: 'L3 + R3',
      presetL1R1Start: 'L1 + R1 + Start',
      presetL1R1Select: 'L1 + R1 + Select',
      presetL2R2Start: 'L2 + R2 + Start',
      presetL1R1L3R3: 'L1 + R1 + L3 + R3',
      presetDownL1R1Y: 'Giù + L1 + R1 + Y',
      presetHomeOnly: 'Solo tasto Home',
      btnHome: 'Home',
      btnSelect: 'Select',
      btnStart: 'Start',
      btnDpadUp: 'Su',
      btnDpadDown: 'Giù',
      btnDpadLeft: 'Sinistra',
      btnDpadRight: 'Destra',
    },
    'pt': {
      settingTitle: 'Atalho do menu no jogo',
      settingSubtitle:
          'Escolha a combinação de botões do controle para abrir o menu no jogo',
      settingSubtitleWithCurrent:
          'Atual: {combo} — Altere a combinação do controle para menus no jogo',
      screenTitle: 'Atalho do menu no jogo',
      activeTitle: 'Combinação ativa',
      activeHint:
          'Aplica-se a todos os emuladores iOS (Libretro, PS1, DS, 3DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 e 2).',
      orHomeSuffix: 'ou Home',
      allowHomeTitle: 'Permitir também o botão Home',
      allowHomeSubtitle:
          'Mantém o botão PS / Xbox / Guia ativo junto com a combinação',
      presetsTitle: 'Combinações rápidas',
      defaultBadge: 'Padrão',
      customTitle: 'Combinação personalizada',
      customSubtitle: 'Escolha entre 2 e 4 botões do controle para pressionar juntos',
      customHintCount: 'Selecione entre 2 e 4 botões ({count}/4)',
      applyCustom: 'Aplicar combinação',
      resetDefault: 'Restaurar padrão',
      savedNotice: 'Atalho do menu salvo: {combo}',
      resetNotice: 'Atalho restaurado para o padrão.',
      presetSelectStart: 'Select + Start',
      presetL3R3: 'L3 + R3',
      presetL1R1Start: 'L1 + R1 + Start',
      presetL1R1Select: 'L1 + R1 + Select',
      presetL2R2Start: 'L2 + R2 + Start',
      presetL1R1L3R3: 'L1 + R1 + L3 + R3',
      presetDownL1R1Y: 'Baixo + L1 + R1 + Y',
      presetHomeOnly: 'Somente botão Home',
      btnHome: 'Home',
      btnSelect: 'Select',
      btnStart: 'Start',
      btnDpadUp: 'Cima',
      btnDpadDown: 'Baixo',
      btnDpadLeft: 'Esquerda',
      btnDpadRight: 'Direita',
    },
    'id': {
      settingTitle: 'Pintasan menu dalam game',
      settingSubtitle:
          'Pilih kombinasi tombol kontroler untuk membuka menu dalam game',
      settingSubtitleWithCurrent:
          'Aktif: {combo} — Ubah kombinasi tombol kontroler untuk menu dalam game',
      screenTitle: 'Pintasan menu dalam game',
      activeTitle: 'Kombinasi aktif',
      activeHint:
          'Berlaku untuk semua emulator iOS (Libretro, PS1, DS, 3DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 & 2).',
      orHomeSuffix: 'atau Home',
      allowHomeTitle: 'Izinkan juga tombol Home',
      allowHomeSubtitle:
          'Biarkan tombol PS / Xbox / Guide tetap aktif bersama kombinasi Anda',
      presetsTitle: 'Preset cepat',
      defaultBadge: 'Bawaan',
      customTitle: 'Kombinasi khusus',
      customSubtitle: 'Pilih 2 hingga 4 tombol kontroler untuk ditekan bersamaan',
      customHintCount: 'Pilih 2 hingga 4 tombol ({count}/4)',
      applyCustom: 'Terapkan kombinasi',
      resetDefault: 'Kembalikan ke bawaan',
      savedNotice: 'Pintasan menu disimpan: {combo}',
      resetNotice: 'Pintasan dikembalikan ke bawaan.',
      presetSelectStart: 'Select + Start',
      presetL3R3: 'L3 + R3',
      presetL1R1Start: 'L1 + R1 + Start',
      presetL1R1Select: 'L1 + R1 + Select',
      presetL2R2Start: 'L2 + R2 + Start',
      presetL1R1L3R3: 'L1 + R1 + L3 + R3',
      presetDownL1R1Y: 'Bawah + L1 + R1 + Y',
      presetHomeOnly: 'Hanya tombol Home',
      btnHome: 'Home',
      btnSelect: 'Select',
      btnStart: 'Start',
      btnDpadUp: 'Atas',
      btnDpadDown: 'Bawah',
      btnDpadLeft: 'Kiri',
      btnDpadRight: 'Kanan',
    },
    'ru': {
      settingTitle: 'Комбинация меню в игре',
      settingSubtitle:
          'Выберите сочетание кнопок геймпада для открытия меню в игре',
      settingSubtitleWithCurrent:
          'Текущая: {combo} — Изменить сочетание кнопок для меню в игре',
      screenTitle: 'Комбинация меню в игре',
      activeTitle: 'Активная комбинация',
      activeHint:
          'Действует во всех эмуляторах iOS (Libretro, PS1, DS, 3DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 и 2).',
      orHomeSuffix: 'или Home',
      allowHomeTitle: 'Также разрешить кнопку Home',
      allowHomeSubtitle:
          'Оставить кнопку PS / Xbox / Guide активной вместе с вашей комбинацией',
      presetsTitle: 'Быстрые пресеты',
      defaultBadge: 'По умолчанию',
      customTitle: 'Своя комбинация',
      customSubtitle: 'Выберите от 2 до 4 кнопок геймпада для одновременного нажатия',
      customHintCount: 'Выберите от 2 до 4 кнопок ({count}/4)',
      applyCustom: 'Применить комбинацию',
      resetDefault: 'Сбросить по умолчанию',
      savedNotice: 'Комбинация меню сохранена: {combo}',
      resetNotice: 'Комбинация сброшена по умолчанию.',
      presetSelectStart: 'Select + Start',
      presetL3R3: 'L3 + R3',
      presetL1R1Start: 'L1 + R1 + Start',
      presetL1R1Select: 'L1 + R1 + Select',
      presetL2R2Start: 'L2 + R2 + Start',
      presetL1R1L3R3: 'L1 + R1 + L3 + R3',
      presetDownL1R1Y: 'Вниз + L1 + R1 + Y',
      presetHomeOnly: 'Только кнопка Home',
      btnHome: 'Home',
      btnSelect: 'Select',
      btnStart: 'Start',
      btnDpadUp: 'Вверх',
      btnDpadDown: 'Вниз',
      btnDpadLeft: 'Влево',
      btnDpadRight: 'Вправо',
    },
    'ja': {
      settingTitle: 'ゲーム内メニューのショートカット',
      settingSubtitle:
          'ゲーム内メニューを開くコントローラーのボタン組み合わせを変更',
      settingSubtitleWithCurrent:
          '現在：{combo} — ゲーム内メニューを開く組み合わせを変更',
      screenTitle: 'ゲーム内メニューのショートカット',
      activeTitle: '現在の組み合わせ',
      activeHint:
          'すべての iOS エミュレーター（Libretro、PS1、DS、3DS、GC/Wii、PS2、PS3、Xbox 360、Switch 1・2）に適用されます。',
      orHomeSuffix: 'または Home',
      allowHomeTitle: 'Home ボタンも有効にする',
      allowHomeSubtitle:
          '選択した組み合わせに加えて PS / Xbox / ガイドボタンも使えるようにします',
      presetsTitle: 'プリセット',
      defaultBadge: 'デフォルト',
      customTitle: 'カスタム組み合わせ',
      customSubtitle: '同時押しするボタンを 2〜4 個選択してください',
      customHintCount: '2〜4 個のボタンを選択（{count}/4）',
      applyCustom: '組み合わせを適用',
      resetDefault: 'デフォルトに戻す',
      savedNotice: 'ショートカットを保存しました：{combo}',
      resetNotice: 'デフォルトに戻しました。',
      presetSelectStart: 'Select + Start',
      presetL3R3: 'L3 + R3',
      presetL1R1Start: 'L1 + R1 + Start',
      presetL1R1Select: 'L1 + R1 + Select',
      presetL2R2Start: 'L2 + R2 + Start',
      presetL1R1L3R3: 'L1 + R1 + L3 + R3',
      presetDownL1R1Y: '下 + L1 + R1 + Y',
      presetHomeOnly: 'Home ボタンのみ',
      btnHome: 'Home',
      btnSelect: 'Select',
      btnStart: 'Start',
      btnDpadUp: '上',
      btnDpadDown: '下',
      btnDpadLeft: '左',
      btnDpadRight: '右',
    },
    'ko': {
      settingTitle: '게임 내 메뉴 단축키',
      settingSubtitle:
          '게임 내 메뉴를 여는 컨트롤러 버튼 조합 선택',
      settingSubtitleWithCurrent:
          '현재: {combo} — 게임 내 메뉴를 여는 버튼 조합 변경',
      screenTitle: '게임 내 메뉴 단축키',
      activeTitle: '현재 조합',
      activeHint:
          '모든 iOS 에뮬레이터(Libretro, PS1, DS, 3DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 & 2)에 적용됩니다.',
      orHomeSuffix: '또는 Home',
      allowHomeTitle: 'Home 버튼도 허용',
      allowHomeSubtitle:
          '선택한 조합과 함께 PS / Xbox / 가이드 버튼도 계속 사용합니다',
      presetsTitle: '빠른 프리셋',
      defaultBadge: '기본값',
      customTitle: '사용자 지정 조합',
      customSubtitle: '동시에 누를 컨트롤러 버튼을 2~4개 선택하세요',
      customHintCount: '버튼 2~4개 선택 ({count}/4)',
      applyCustom: '조합 적용',
      resetDefault: '기본값으로 재설정',
      savedNotice: '단축키가 저장되었습니다: {combo}',
      resetNotice: '기본값으로 재설정되었습니다.',
      presetSelectStart: 'Select + Start',
      presetL3R3: 'L3 + R3',
      presetL1R1Start: 'L1 + R1 + Start',
      presetL1R1Select: 'L1 + R1 + Select',
      presetL2R2Start: 'L2 + R2 + Start',
      presetL1R1L3R3: 'L1 + R1 + L3 + R3',
      presetDownL1R1Y: '아래 + L1 + R1 + Y',
      presetHomeOnly: 'Home 버튼만',
      btnHome: 'Home',
      btnSelect: 'Select',
      btnStart: 'Start',
      btnDpadUp: '위',
      btnDpadDown: '아래',
      btnDpadLeft: '왼쪽',
      btnDpadRight: '오른쪽',
    },
    'zh': {
      settingTitle: '游戏内菜单快捷键',
      settingSubtitle: '选择打开游戏内菜单的手柄按键组合',
      settingSubtitleWithCurrent: '当前：{combo} — 修改游戏内菜单的手柄组合键',
      screenTitle: '游戏内菜单快捷键',
      activeTitle: '当前组合',
      activeHint:
          '适用于所有 iOS 模拟器（Libretro、PS1、DS、3DS、GC/Wii、PS2、PS3、Xbox 360、Switch 1 与 2）。',
      orHomeSuffix: '或 Home',
      allowHomeTitle: '同时允许 Home 键',
      allowHomeSubtitle: '在所选组合键之外保留 PS / Xbox / 导航键打开菜单',
      presetsTitle: '快捷预设',
      defaultBadge: '默认',
      customTitle: '自定义组合',
      customSubtitle: '选择 2 到 4 个同时按下的手柄按键',
      customHintCount: '请选择 2 到 4 个按键（{count}/4）',
      applyCustom: '应用组合',
      resetDefault: '恢复默认',
      savedNotice: '已保存游戏内菜单快捷键：{combo}',
      resetNotice: '已恢复默认快捷键。',
      presetSelectStart: 'Select + Start',
      presetL3R3: 'L3 + R3',
      presetL1R1Start: 'L1 + R1 + Start',
      presetL1R1Select: 'L1 + R1 + Select',
      presetL2R2Start: 'L2 + R2 + Start',
      presetL1R1L3R3: 'L1 + R1 + L3 + R3',
      presetDownL1R1Y: '下 + L1 + R1 + Y',
      presetHomeOnly: '仅 Home 键',
      btnHome: 'Home',
      btnSelect: 'Select',
      btnStart: 'Start',
      btnDpadUp: '上',
      btnDpadDown: '下',
      btnDpadLeft: '左',
      btnDpadRight: '右',
    },
    'zh_Hant': {
      settingTitle: '遊戲內選單快捷鍵',
      settingSubtitle: '選擇開啟遊戲內選單的手把按鍵組合',
      settingSubtitleWithCurrent: '目前：{combo} — 修改遊戲內選單的手把組合鍵',
      screenTitle: '遊戲內選單快捷鍵',
      activeTitle: '目前組合',
      activeHint:
          '適用於所有 iOS 模擬器（Libretro、PS1、DS、3DS、GC/Wii、PS2、PS3、Xbox 360、Switch 1 與 2）。',
      orHomeSuffix: '或 Home',
      allowHomeTitle: '同時允許 Home 鍵',
      allowHomeSubtitle: '在所選組合鍵之外保留 PS / Xbox / 導覽鍵開啟選單',
      presetsTitle: '快速預設',
      defaultBadge: '預設',
      customTitle: '自訂組合',
      customSubtitle: '選擇 2 到 4 個同時按下的手把按鍵',
      customHintCount: '請選擇 2 到 4 個按鍵（{count}/4）',
      applyCustom: '套用組合',
      resetDefault: '恢復預設',
      savedNotice: '已儲存遊戲內選單快捷鍵：{combo}',
      resetNotice: '已恢復預設快捷鍵。',
      presetSelectStart: 'Select + Start',
      presetL3R3: 'L3 + R3',
      presetL1R1Start: 'L1 + R1 + Start',
      presetL1R1Select: 'L1 + R1 + Select',
      presetL2R2Start: 'L2 + R2 + Start',
      presetL1R1L3R3: 'L1 + R1 + L3 + R3',
      presetDownL1R1Y: '下 + L1 + R1 + Y',
      presetHomeOnly: '僅 Home 鍵',
      btnHome: 'Home',
      btnSelect: 'Select',
      btnStart: 'Start',
      btnDpadUp: '上',
      btnDpadDown: '下',
      btnDpadLeft: '左',
      btnDpadRight: '右',
    },
  };

  static String _localeKey(BuildContext context) {
    final locale = Localizations.maybeLocaleOf(context);
    if (locale == null) return 'en';
    final lang = locale.languageCode.toLowerCase();
    if (lang == 'zh') {
      final script = locale.scriptCode?.toLowerCase() ?? '';
      final country = locale.countryCode?.toUpperCase() ?? '';
      if (script == 'hant' ||
          country == 'TW' ||
          country == 'HK' ||
          country == 'MO') {
        return 'zh_Hant';
      }
      return 'zh';
    }
    return values.containsKey(lang) ? lang : 'en';
  }

  static String text(BuildContext context, String key) {
    final table = values[_localeKey(context)] ?? values['en']!;
    return table[key] ?? values['en']![key] ?? key;
  }

  static String format(
    BuildContext context,
    String key,
    Map<String, Object?> params,
  ) {
    var result = text(context, key);
    params.forEach((k, v) {
      result = result.replaceAll('{$k}', '${v ?? ''}');
    });
    return result;
  }

  static String buttonLabel(BuildContext context, String token) {
    switch (token) {
      case 'home':
        return text(context, btnHome);
      case 'select':
        return text(context, btnSelect);
      case 'start':
        return text(context, btnStart);
      case 'l1':
        return 'L1';
      case 'r1':
        return 'R1';
      case 'l2':
        return 'L2';
      case 'r2':
        return 'R2';
      case 'l3':
        return 'L3';
      case 'r3':
        return 'R3';
      case 'dpad_up':
        return text(context, btnDpadUp);
      case 'dpad_down':
        return text(context, btnDpadDown);
      case 'dpad_left':
        return text(context, btnDpadLeft);
      case 'dpad_right':
        return text(context, btnDpadRight);
      case 'a':
        return 'A';
      case 'b':
        return 'B';
      case 'x':
        return 'X';
      case 'y':
        return 'Y';
      default:
        return token.toUpperCase();
    }
  }

  static String formatCombo(
    BuildContext context,
    List<String> tokens, {
    bool includeOrHome = false,
    bool allowHome = true,
  }) {
    final isHomeOnly = tokens.length == 1 && tokens.first == 'home';
    if (isHomeOnly) {
      return text(context, btnHome);
    }
    final base = tokens.map((tok) => buttonLabel(context, tok)).join(' + ');
    if (includeOrHome && allowHome && !tokens.contains('home')) {
      return '$base (${text(context, orHomeSuffix)})';
    }
    return base;
  }
}
