import 'dart:io';

import 'package:flutter/material.dart';
import 'package:hinoki_internal_bridge/hinoki_internal_bridge.dart';
import 'package:stikjit_bridge/stikjit_bridge.dart';

import '../l10n/pairing_file_locale.dart';
import '../main.dart' show rootNavigatorKey;
import 'logger_service.dart';
import 'pairing_file_service.dart';

class HinokiJitOutcome {
  const HinokiJitOutcome.ok() : error = null, detail = null;
  const HinokiJitOutcome.failure(this.error, [this.detail]);

  final String? error;
  final String? detail;
  bool get success => error == null;
}

/// Ensures JIT and Hinoki's iOS 26/TXM Dynarmic code-cache pool are ready
/// before booting a PS Vita title, using RewindBox's dedicated HinokiJITHelper.
abstract final class HinokiJitService {
  static final _log = LoggerService.instance;

  static Future<HinokiJitOutcome> ensure({
    bool allowInteractivePairingPrompt = true,
  }) async {
    final state = await HinokiInternalBridge.jitState();
    if (state == null) {
      return const HinokiJitOutcome.failure('jitUnavailable');
    }
    if (state.transportProblem != null) {
      return HinokiJitOutcome.failure('jitUnavailable', state.transportProblem);
    }
    if (!state.needsTool && state.csDebugged) {
      return const HinokiJitOutcome.ok();
    }
    if (state.poolReady) {
      return const HinokiJitOutcome.ok();
    }

    final requiresCoreHandshake = state.needsTool;
    if (requiresCoreHandshake &&
        state.toolAttached &&
        !state.handshakeActive) {
      return const HinokiJitOutcome.failure(
        'jitAttachFailed',
        'a debugger is attached without a live Hinoki helper handshake; relaunch RewindBox',
      );
    }

    final needAttach = requiresCoreHandshake
        ? !state.handshakeActive
        : (!state.toolAttached && !state.csDebugged);

    if (needAttach) {
      final File? pairing = await _ensurePairingFile(
        allowInteractivePrompt: allowInteractivePairingPrompt,
      );
      if (pairing == null) {
        return const HinokiJitOutcome.failure('pairingRequired');
      }
      try {
        await StikjitBridge.probeLocalDevVpnRoute();
      } catch (e) {
        _log.w('Hinoki LocalDevVPN probe failed: $e');
        return HinokiJitOutcome.failure('jitAttachFailed', e.toString());
      }
      Map<String, dynamic> attach;
      try {
        attach = await HinokiInternalBridge.prepareJit(
          pairingFilePath: pairing.path,
          requiresCoreHandshake: requiresCoreHandshake,
        );
      } catch (e) {
        return HinokiJitOutcome.failure('jitAttachFailed', e.toString());
      }
      if (attach['success'] != true ||
          attach['helperConnected'] != true ||
          attach['pidAttached'] != true ||
          attach['debugged'] != true) {
        return HinokiJitOutcome.failure(
          'jitAttachFailed',
          attach['message']?.toString(),
        );
      }
    }

    if (requiresCoreHandshake) {
      final pool = await HinokiInternalBridge.prepareJitPool();
      if (pool['ok'] != true) {
        await HinokiInternalBridge.abortJit();
        return HinokiJitOutcome.failure(
          'jitUnavailable',
          pool['error']?.toString() ?? 'JIT pool preparation failed',
        );
      }
    } else if (needAttach) {
      final done = await HinokiInternalBridge.completeJit();
      if (done['success'] != true) {
        return HinokiJitOutcome.failure(
          'jitAttachFailed',
          done['message']?.toString(),
        );
      }
    }
    return const HinokiJitOutcome.ok();
  }

  static Future<File?> _ensurePairingFile({
    required bool allowInteractivePrompt,
  }) async {
    if (await PairingFileService.hasStoredPairingFile()) {
      return PairingFileService.storedFile();
    }
    if (!allowInteractivePrompt) {
      return null;
    }
    final context = rootNavigatorKey.currentContext;
    if (context != null && context.mounted) {
      final accepted = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          title: Text(
            PairingFileLocale.get(dialogContext, PairingFileLocale.setupTitle),
          ),
          content: Text(
            PairingFileLocale.get(dialogContext, PairingFileLocale.setupBody),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(
                PairingFileLocale.get(dialogContext, PairingFileLocale.later),
              ),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              icon: const Icon(Icons.folder_open),
              label: Text(
                PairingFileLocale.get(
                  dialogContext,
                  PairingFileLocale.chooseFile,
                ),
              ),
            ),
          ],
        ),
      );
      if (accepted != true) return null;
    }
    final dialogTitle = context != null && context.mounted
        ? PairingFileLocale.get(context, PairingFileLocale.pickerTitle)
        : 'Select your pairing file';
    final imported = await PairingFileService.importFromPicker(
      dialogTitle: dialogTitle,
    );
    return imported?.file;
  }
}
