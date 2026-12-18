import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../providers/app_providers.dart';

/// Engine connection indicator for the status bar.
///
/// Shows whether Resect can reach the emulation engine, with a Connect action
/// when it cannot. It used to watch the call-graph source, which runs in
/// process and is therefore always connected — so the bar read green whether
/// or not Renode was up, which is the opposite of what the dot is for.
class ConnectionStatusIndicator extends ConsumerWidget {
  const ConnectionStatusIndicator({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final connectionAsync = ref.watch(connectionStatusProvider);

    return connectionAsync.when(
      data: (isConnected) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Status indicator dot
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: isConnected ? Colors.green : Colors.red,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 6),
          
          // Status text
          Text(
            isConnected ? 'Engine connected' : 'Engine not connected',
            style: TextStyle(
              fontSize: 11,
              color: isConnected ? Colors.green : Colors.red,
            ),
          ),
          
          // Reconnect button if disconnected
          if (!isConnected) ...[
            const SizedBox(width: 8),
            InkWell(
              onTap: () => _reconnect(ref),
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Text(
                  'Connect',
                  style: TextStyle(
                    fontSize: 11,
                    color: Colors.blue,
                    decoration: TextDecoration.underline,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
      loading: () => const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 8,
            height: 8,
            child: CircularProgressIndicator(strokeWidth: 1),
          ),
          SizedBox(width: 6),
          Text('Connecting to engine…', style: TextStyle(fontSize: 11)),
        ],
      ),
      error: (error, stack) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: const BoxDecoration(
              color: Colors.orange,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 6),
          const Text(
            'Engine connection error',
            style: TextStyle(fontSize: 11, color: Colors.orange),
          ),
        ],
      ),
    );
  }

  /// Re-establish the in-process call-graph source.
  /// Starts the engine if it is not running, then connects the controller.
  /// Connecting alone is not enough when nothing is listening yet.
  Future<void> _reconnect(WidgetRef ref) async {
    final orchestrator = ref.read(emulationOrchestratorProvider);
    await orchestrator.engineLifecycle.start();
    await orchestrator.emulationController.connect();
  }
}
