import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/category_model.dart';
import '../models/group_model.dart';
import '../services/assistant_service.dart';
import '../services/firestore_service.dart';

class AssistantChatScreen extends StatefulWidget {
  const AssistantChatScreen({super.key});

  @override
  State<AssistantChatScreen> createState() => _AssistantChatScreenState();
}

class _AssistantChatScreenState extends State<AssistantChatScreen> {
  static const _welcomeMessage =
      '¡Hola! Soy el asistente de SplitEasy. Puedo ayudarte a organizar '
      'grupos y gastos, además de resolver dudas. Si falta información, te '
      'preguntaré y confirmaré cualquier cambio antes de guardarlo. ¿Qué '
      'necesitas?';
  static const _maxMessageLength = 2000;

  final _service = AssistantService();
  final _firestoreService = FirestoreService();
  final _textController = TextEditingController();
  final _scrollController = ScrollController();
  final _messages = <_ChatMessage>[
    const _ChatMessage(text: _welcomeMessage, isUser: false),
  ];
  final _history = <Map<String, String>>[];
  AssistantAction? _pendingAction;
  Map<String, GroupModel> _currentGroups = const {};
  bool _isSending = false;

  @override
  void dispose() {
    _textController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _sendMessage() async {
    final text = _textController.text.trim();
    if (_isSending || _pendingAction != null || text.isEmpty) return;
    if (text.length > _maxMessageLength) {
      _showMessage('El mensaje no puede superar los 2.000 caracteres.');
      return;
    }

    _textController.clear();
    final requestHistory = [
      ..._history,
      {'role': 'user', 'text': text},
    ];
    if (requestHistory.length > 12) {
      requestHistory.removeRange(0, 2);
    }

    setState(() {
      _messages.add(_ChatMessage(text: text, isUser: true));
      _isSending = true;
    });
    _scrollToLatest();

    try {
      final user = FirebaseAuth.instance.currentUser;
      final groups = user == null
          ? <GroupModel>[]
          : await _firestoreService.getCurrentUserGroups();
      final availableGroups = groups.take(20).toList();
      final reply = await _service.sendMessage(
        requestHistory,
        context: {
          'user': {
            'id': user?.uid ?? '',
            'name': user?.displayName ?? user?.email ?? 'Usuario',
          },
          'groups': availableGroups.map(_assistantGroupContext).toList(),
        },
      );
      if (!mounted) return;
      final replyText = reply.text.isNotEmpty
          ? reply.text
          : reply.action == null
          ? ''
          : 'Preparé esta acción. Revísala antes de confirmar.';
      _currentGroups = {for (final group in availableGroups) group.id: group};
      if (reply.action != null) _describeAction(reply.action!);
      _history
        ..clear()
        ..addAll(requestHistory)
        ..add({'role': 'model', 'text': replyText});
      if (_history.length > 12) {
        _history.removeRange(0, 2);
      }
      setState(() {
        _pendingAction = reply.action;
        if (replyText.isNotEmpty) {
          _messages.add(_ChatMessage(text: replyText, isUser: false));
        }
      });
    } on AssistantServiceException catch (error) {
      if (!mounted) return;
      setState(
        () => _messages.add(
          _ChatMessage(text: _getAssistantErrorMessage(error), isUser: false),
        ),
      );
    } on FormatException catch (error) {
      if (!mounted) return;
      setState(
        () => _messages.add(
          _ChatMessage(
            text:
                'No pude validar la respuesta del asistente: ${error.message}',
            isUser: false,
          ),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      setState(
        () => _messages.add(
          const _ChatMessage(
            text:
                'No pude cargar tus grupos o conectar con el asistente. '
                'Revisa tu conexión e inténtalo nuevamente.',
            isUser: false,
          ),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _isSending = false);
        _scrollToLatest();
      }
    }
  }

  Map<String, dynamic> _assistantGroupContext(GroupModel group) => {
    'id': group.id,
    'name': group.name,
    'description': group.description,
    'memberIds': group.memberIds,
    'memberNames': group.memberNames,
    'categories': {
      ...defaultCategories.map((category) => category.name),
      ...group.customCategories,
    }.toList(),
  };

  String _describeAction(AssistantAction action) {
    final arguments = action.arguments;
    if (action.type == 'create_group') {
      return 'Crear el grupo "${_requiredString(arguments, 'name')}"\n'
          'Descripción: ${_requiredString(arguments, 'description')}';
    }

    final groupId = _requiredString(arguments, 'group_id');
    final group = _currentGroups[groupId];
    if (group == null) {
      throw const FormatException(
        'El grupo seleccionado ya no está disponible.',
      );
    }
    final payerId = _requiredString(arguments, 'payer_id');
    final participantIds = _stringList(arguments['participant_ids']);
    if (!group.memberIds.contains(payerId) ||
        participantIds.any((id) => !group.memberIds.contains(id))) {
      throw const FormatException(
        'La acción incluye integrantes que no pertenecen al grupo.',
      );
    }
    final participants = participantIds
        .map((id) => group.memberNames[id] ?? 'Integrante')
        .join(', ');
    final amount = _requiredAmount(arguments['amount']);
    if (amount > 1_000_000_000) {
      throw const FormatException('El monto indicado supera el límite.');
    }
    final description = _requiredString(arguments, 'description');
    final category = _requiredString(arguments, 'category');
    if (description.length > 120 ||
        category.length > 60 ||
        !defaultCategories.any((item) => item.name == category) &&
            !group.customCategories.contains(category)) {
      throw const FormatException(
        'La descripción o categoría del gasto no es válida.',
      );
    }
    final splitMode = _requiredString(arguments, 'split_mode');
    final shares = _participantShares(arguments['participant_shares']);
    if (!const {'equal', 'amounts', 'percentages'}.contains(splitMode) ||
        splitMode != 'equal' &&
            (shares.length != participantIds.length ||
                !shares.keys.toSet().containsAll(participantIds))) {
      throw const FormatException('La división del gasto no es válida.');
    }
    if (splitMode != 'equal') {
      final shareTotal = shares.values.fold<double>(
        0,
        (total, value) => total + value,
      );
      final expectedTotal = splitMode == 'percentages' ? 100.0 : amount;
      if ((shareTotal - expectedTotal).abs() > 0.01) {
        throw const FormatException('La división del gasto no suma el total.');
      }
    }
    final splitSummary = switch (splitMode) {
      'equal' => 'Partes iguales',
      'amounts' =>
        participantIds
            .map(
              (id) =>
                  '${group.memberNames[id] ?? 'Integrante'}: '
                  '${shares[id]!.toStringAsFixed(2)}',
            )
            .join(', '),
      'percentages' =>
        participantIds
            .map(
              (id) =>
                  '${group.memberNames[id] ?? 'Integrante'}: '
                  '${shares[id]!.toStringAsFixed(2)}%',
            )
            .join(', '),
      _ => '',
    };
    return 'Grupo: ${group.name}\n'
        'Gasto: $description\n'
        'Monto: ${amount.toStringAsFixed(2)}\n'
        'Categoría: $category\n'
        'Pagó: ${group.memberNames[payerId] ?? 'Integrante'}\n'
        'Se divide entre: $participants\n'
        'Distribución: $splitSummary';
  }

  String _requiredString(Map<String, dynamic> values, String key) {
    final value = values[key];
    if (value is! String || value.trim().isEmpty) {
      throw FormatException('Falta el dato "$key" en la acción.');
    }
    return value.trim();
  }

  double _requiredAmount(Object? value) {
    if (value is! num || !value.toDouble().isFinite || value <= 0) {
      throw const FormatException('El monto indicado no es válido.');
    }
    return value.toDouble();
  }

  List<String> _stringList(Object? value) {
    if (value is! List || value.any((item) => item is! String)) {
      throw const FormatException('La lista de integrantes no es válida.');
    }
    final result = value.cast<String>();
    if (result.isEmpty || result.toSet().length != result.length) {
      throw const FormatException('Selecciona integrantes válidos.');
    }
    return result;
  }

  Map<String, double> _participantShares(Object? value) {
    if (value == null) return const {};
    if (value is! List) {
      throw const FormatException('La división personalizada no es válida.');
    }
    final shares = <String, double>{};
    for (final item in value) {
      if (item is! Map ||
          item['member_id'] is! String ||
          item['value'] is! num) {
        throw const FormatException('La división personalizada no es válida.');
      }
      final memberId = (item['member_id'] as String).trim();
      final amount = (item['value'] as num).toDouble();
      if (memberId.isEmpty ||
          !amount.isFinite ||
          amount < 0 ||
          shares.containsKey(memberId)) {
        throw const FormatException('La división personalizada no es válida.');
      }
      shares[memberId] = amount;
    }
    return shares;
  }

  Future<void> _confirmAction() async {
    final action = _pendingAction;
    if (_isSending || action == null) return;
    setState(() => _isSending = true);

    var successMessage = '';
    String? createdInvitationCode;
    try {
      final arguments = action.arguments;
      if (action.type == 'create_group') {
        final name = _requiredString(arguments, 'name');
        final description = _requiredString(arguments, 'description');
        if (name.length > 60 || description.length > 240) {
          throw const FormatException(
            'El nombre o descripción supera el límite.',
          );
        }
        final result = await _firestoreService.createGroup(
          name: name,
          description: description,
          memberNames: const {},
        );
        createdInvitationCode = result.invitationCode;
        successMessage =
            'Se creó el grupo "$name". Comparte el código para recibir '
            'solicitudes de ingreso.';
      } else if (action.type == 'add_expense') {
        final groupId = _requiredString(arguments, 'group_id');
        final group = _currentGroups[groupId];
        if (group == null) {
          throw const FormatException(
            'El grupo ya no está disponible. Vuelve a intentarlo.',
          );
        }
        final description = _requiredString(arguments, 'description');
        final category = _requiredString(arguments, 'category');
        final payerId = _requiredString(arguments, 'payer_id');
        final participantIds = _stringList(arguments['participant_ids']);
        final splitMode = _requiredString(arguments, 'split_mode');
        final dateValue = arguments['date'];
        final date = dateValue is String
            ? DateTime.tryParse(dateValue)
            : DateTime.now();
        if (date == null ||
            dateValue is String && dateValue.length != 10 ||
            description.length > 120 ||
            category.length > 60 ||
            !group.memberIds.contains(payerId) ||
            participantIds.any((id) => !group.memberIds.contains(id))) {
          throw const FormatException('Los datos del gasto no son válidos.');
        }
        await _firestoreService.addAssistantExpense(
          groupId: groupId,
          description: description,
          amount: _requiredAmount(arguments['amount']),
          category: category,
          payerId: payerId,
          participantIds: participantIds,
          splitMode: splitMode,
          participantShares: _participantShares(
            arguments['participant_shares'],
          ),
          date: date,
        );
        successMessage =
            'Se registró "$description" por ${_requiredAmount(arguments['amount']).toStringAsFixed(2)} '
            'en el grupo "${group.name}".';
      } else {
        throw const FormatException('La acción solicitada no es compatible.');
      }

      if (!mounted) return;
      setState(() {
        _pendingAction = null;
        _messages.add(
          _ChatMessage(
            text: successMessage,
            isUser: false,
            invitationCode: createdInvitationCode,
          ),
        );
        _history.add({'role': 'model', 'text': successMessage});
      });
    } catch (error) {
      if (!mounted) return;
      _showMessage('No se pudo completar la acción: $error');
    } finally {
      if (mounted) {
        setState(() => _isSending = false);
        _scrollToLatest();
      }
    }
  }

  void _cancelAction() {
    if (_isSending || _pendingAction == null) return;
    const message = 'Acción cancelada. No se guardaron cambios.';
    setState(() {
      _pendingAction = null;
      _messages.add(const _ChatMessage(text: message, isUser: false));
      _history.add(const {'role': 'model', 'text': message});
    });
    _scrollToLatest();
  }

  String _getAssistantErrorMessage(AssistantServiceException error) {
    switch (error.code) {
      case 'unauthenticated':
        return 'Inicia sesión nuevamente para usar el asistente.';
      case 'resource-exhausted':
        return 'Alcanzaste el límite temporal de mensajes. Espera un minuto '
            'e inténtalo otra vez.';
      case 'invalid-argument':
        return 'El mensaje no es válido o es demasiado largo.';
      case 'unavailable':
        return 'El asistente no está disponible por el momento. Inténtalo '
            'más tarde.';
      case 'not-configured':
        return 'Falta configurar la URL del asistente. Revisa los pasos del '
            'README.';
      default:
        return 'No se pudo obtener una respuesta. Inténtalo nuevamente.';
    }
  }

  void _startNewConversation() {
    if (_isSending) return;
    setState(() {
      _history.clear();
      _pendingAction = null;
      _messages
        ..clear()
        ..add(const _ChatMessage(text: _welcomeMessage, isUser: false));
    });
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _scrollToLatest() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Asistente IA'),
        actions: [
          IconButton(
            tooltip: 'Nueva conversación',
            onPressed: _isSending ? null : _startNewConversation,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Column(
              children: [
                Expanded(
                  child: ListView.builder(
                    controller: _scrollController,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 20,
                    ),
                    itemCount:
                        _messages.length +
                        (_pendingAction == null ? 0 : 1) +
                        (_isSending ? 1 : 0),
                    itemBuilder: (context, index) {
                      if (index < _messages.length) {
                        return _MessageBubble(message: _messages[index]);
                      }
                      if (_pendingAction != null && index == _messages.length) {
                        return _AssistantActionCard(
                          title: _pendingAction!.type == 'create_group'
                              ? 'Confirmar creación del grupo'
                              : 'Confirmar registro del gasto',
                          summary: _describeAction(_pendingAction!),
                          isProcessing: _isSending,
                          onConfirm: _confirmAction,
                          onCancel: _cancelAction,
                        );
                      }
                      if (_isSending) {
                        return const _TypingIndicator();
                      }
                      return const SizedBox.shrink();
                    },
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Text(
                    'La conversación no se guarda. Solo se comparte con el '
                    'asistente la información básica de tus grupos e integrantes.',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _textController,
                          enabled: !_isSending && _pendingAction == null,
                          minLines: 1,
                          maxLines: 5,
                          maxLength: _maxMessageLength,
                          textCapitalization: TextCapitalization.sentences,
                          textInputAction: TextInputAction.send,
                          onSubmitted: (_) => _sendMessage(),
                          decoration: InputDecoration(
                            hintText: 'Escribe tu mensaje...',
                            counterText: '',
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(24),
                            ),
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 18,
                              vertical: 12,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.filled(
                        tooltip: 'Enviar mensaje',
                        onPressed: _isSending || _pendingAction != null
                            ? null
                            : _sendMessage,
                        icon: const Icon(Icons.send_rounded),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ChatMessage {
  const _ChatMessage({
    required this.text,
    required this.isUser,
    this.invitationCode,
  });

  final String text;
  final bool isUser;
  final String? invitationCode;
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({required this.message});

  final _ChatMessage message;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final alignment = message.isUser
        ? CrossAxisAlignment.end
        : CrossAxisAlignment.start;
    final background = message.isUser
        ? colors.primaryContainer
        : colors.surfaceContainerHighest;
    final foreground = message.isUser
        ? colors.onPrimaryContainer
        : colors.onSurface;

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: alignment,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: MediaQuery.sizeOf(context).width * 0.78,
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: background,
                borderRadius: BorderRadius.circular(18),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SelectableText(
                      message.text,
                      style: TextStyle(color: foreground, height: 1.4),
                    ),
                    if (message.invitationCode case final code?)
                      TextButton.icon(
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(text: code));
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('Código copiado.')),
                          );
                        },
                        icon: const Icon(Icons.copy_rounded),
                        label: const Text('Copiar código de invitación'),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AssistantActionCard extends StatelessWidget {
  const _AssistantActionCard({
    required this.title,
    required this.summary,
    required this.isProcessing,
    required this.onConfirm,
    required this.onCancel,
  });

  final String title;
  final String summary;
  final bool isProcessing;
  final VoidCallback onConfirm;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Card(
        color: colors.primaryContainer,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.auto_awesome_rounded, color: colors.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      title,
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              SelectableText(summary),
              const SizedBox(height: 12),
              if (isProcessing)
                const LinearProgressIndicator()
              else
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton(
                      onPressed: onCancel,
                      child: const Text('Cancelar'),
                    ),
                    FilledButton.icon(
                      onPressed: onConfirm,
                      icon: const Icon(Icons.check_rounded),
                      label: const Text('Confirmar'),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TypingIndicator extends StatelessWidget {
  const _TypingIndicator();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: colors.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(18),
          ),
          child: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 18, vertical: 14),
            child: SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
        ),
      ),
    );
  }
}
