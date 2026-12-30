import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:printing/printing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/auth/admin_access_service.dart';
import '../../core/auth/admin_auth_controller.dart';
import '../../core/auth/auth_service.dart';
import '../../core/access/workshop_deactivation_notice.dart';
import '../../core/access/developer_support_contact.dart';
import '../../core/branding/workshop_brand.dart';
import '../../core/branding/workshop_dashboard_preferences.dart';
import '../../core/chat/chat_repository.dart';
import '../../core/chat/chat_attachment_actions.dart';
import '../../core/chat/local_chat_store.dart';
import '../../core/client/client_service_store.dart';
import '../../core/client/service_report_pdf_service.dart';
import '../../core/commerce/commerce_models.dart';
import '../../core/commerce/product_gallery.dart';
import '../../core/commerce/commerce_receipt_service.dart';
import '../../core/commerce/commerce_store.dart';
import '../../core/commerce/inventory_models.dart';
import '../../core/networking/api_client.dart';
import '../../core/notifications/app_notifications.dart';
import '../../core/staff/workshop_mechanic_store.dart';
import '../../core/auth/local_workshop_admin_store.dart';
import '../../core/tenant/tenant_context.dart';
import '../../core/workshops/trial_extension_service.dart';
import '../../core/workshops/workshop_clients_service.dart';
import '../../core/workshops/workshop_feedback_store.dart';
import '../../core/workshops/workshop_repository.dart';
import '../../core/workshops/workshop.dart';
import '../admin_customization/admin_customization_screen.dart';
import '../settings/credential_settings_screen.dart';
import '../access/role_access_screen.dart';

/// Panel administrativo asociado al taller activo de la sesión.
class AdminDashboardScreen extends StatelessWidget {
  const AdminDashboardScreen({
    super.key,
    required this.brandController,
    required this.userName,
    required this.tenantContext,
    this.localAdminStore,
  });

  final WorkshopBrandController brandController;
  final String userName;
  final TenantContext tenantContext;
  final LocalWorkshopAdminStore? localAdminStore;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<WorkshopBrand>(
      valueListenable: brandController,
      builder: (context, brand, _) => _TrialAccessGate(
        store: localAdminStore,
        brand: brand,
        tenantContext: tenantContext,
        onDeactivated: () => _signOut(context),
        child: _DashboardScaffold(
          brand: brand,
          brandController: brandController,
          tenantContext: tenantContext,
          title: 'Panel administrativo',
          greeting: 'Hola, $userName',
          workshopId: tenantContext.currentTenantId,
          localAdminStore: localAdminStore,
          onLogout: () => _signOut(context),
          items: const [
            (
              Icons.calendar_month_outlined,
              'Agenda',
              'Organiza tus citas y servicios',
            ),
            (
              Icons.groups_2_outlined,
              'Equipo',
              'Administra técnicos y permisos',
            ),
            (
              Icons.inventory_2_outlined,
              'Inventario',
              'Controla repuestos y existencias',
            ),
            (
              Icons.insights_outlined,
              'Reportes',
              'Consulta el rendimiento del taller',
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _signOut(BuildContext context) async {
    await AuthService().signOut();
    await localAdminStore?.signOut();
    await tenantContext.clear();
    brandController.value = WorkshopBrand.defaultBrand;
    if (!context.mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute<void>(
        builder: (_) => RoleAccessScreen(
          tenantContext: tenantContext,
          brandController: brandController,
          authController: AdminAuthController(),
        ),
      ),
      (_) => false,
    );
  }
}

class _TrialAccessGate extends StatefulWidget {
  const _TrialAccessGate({
    required this.store,
    required this.brand,
    required this.tenantContext,
    required this.onDeactivated,
    required this.child,
  });

  final LocalWorkshopAdminStore? store;
  final WorkshopBrand brand;
  final TenantContext tenantContext;
  final Future<void> Function() onDeactivated;
  final Widget child;

  @override
  State<_TrialAccessGate> createState() => _TrialAccessGateState();
}

class _TrialAccessGateState extends State<_TrialAccessGate> {
  String? _verifiedUser;
  String? _verifiedWorkshop;
  bool _checking = false;
  bool _denied = false;
  StreamSubscription<AuthState>? _sessionChanges;
  final _trialExtensionService = TrialExtensionService();
  LocalWorkshopAdminAccount? _account;
  AdminAccessRole? _cloudAccessRole;
  Timer? _timer;
  RealtimeChannel? _availabilityChannel;
  bool _showingDeactivation = false;
  bool _workshopDeactivatedInCloud = false;
  DeveloperSupportContact _supportContact = DeveloperSupportContact.fallback;

  @override
  void initState() {
    super.initState();
    if (ApiClient.cloudEnabled) {
      _sessionChanges = ApiClient().client.auth.onAuthStateChange.listen((event) {
        if (mounted && _verifiedUser != null &&
            event.session?.user.id != _verifiedUser) {
          setState(() => _denied = true);
        }
      });
      widget.tenantContext.addListener(_tenantChanged);
    }
    _refresh();
    _loadSupportContact();
    _listenForWorkshopAvailability();
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => _refresh());
  }

  void _tenantChanged() {
    if (_verifiedWorkshop != widget.tenantContext.currentTenantId) {
      setState(() => _denied = true);
    }
  }

  Future<void> _loadSupportContact() async {
    final contact = await DeveloperSupportContact.load();
    if (!mounted) return;
    setState(() => _supportContact = contact);
  }

  void _listenForWorkshopAvailability() {
    final workshopId = widget.tenantContext.currentTenantId;
    if (!ApiClient.cloudEnabled || workshopId.isEmpty) return;
    _availabilityChannel = ApiClient().client
        .channel('workshop-availability-admin-$workshopId')
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'workshops',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'id',
            value: workshopId,
          ),
          callback: (_) => _refresh(),
        )
        .subscribe();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _sessionChanges?.cancel();
    widget.tenantContext.removeListener(_tenantChanged);
    if (_availabilityChannel != null) {
      ApiClient().client.removeChannel(_availabilityChannel!);
    }
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_checking || _denied) return;
    _checking = true;
    try {
      if (ApiClient.cloudEnabled) {
        final client = ApiClient().client;
        final id = widget.tenantContext.currentTenantId;
        final uid = client.auth.currentUser?.id;
        if (uid == null || id.isEmpty ||
            (_verifiedUser != null && _verifiedUser != uid)) {
          setState(() => _denied = true);
          return;
        }
        final ownerOnly = WorkshopRepository.requiresCreator(client.auth.currentUser!);
        final membership = await client.from('workshop_members')
            .select('workshop_id, workshops!inner(created_by)')
            .eq('workshop_id', id)
            .eq('user_id', uid)
            .eq('status', 'active')
            .inFilter('role', ownerOnly ? ['owner'] : ['owner', 'admin']).maybeSingle();
        if (!mounted) return;
        if (membership == null ||
            (ownerOnly && membership['workshops']?['created_by'] != uid) ||
            client.auth.currentUser?.id != uid ||
            widget.tenantContext.currentTenantId != id) {
          setState(() => _denied = true);
          return;
        }
        _verifiedUser = uid;
        _verifiedWorkshop = id;
      }
      await _refreshAvailability();
    } catch (_) {
      if (mounted) setState(() => _denied = true);
    } finally {
      _checking = false;
    }
  }

  Future<void> _refreshAvailability() async {
    LocalWorkshopAdminAccount? account;
    if (widget.store != null) {
      account = await widget.store!.loadAccount();
    }

    var deactivatedInCloud = false;
    try {
      if (ApiClient.cloudEnabled &&
          widget.tenantContext.currentTenantId.isNotEmpty) {
        deactivatedInCloud = !(await WorkshopRepository().isAvailableForClients(
          widget.tenantContext.currentTenantId,
        ));
      }
    } catch (_) {
      // Una falla temporal de red no debe expulsar una sesión abierta.
    }

    AdminAccessRole? role;
    if (widget.store == null) {
      try {
        role = await AdminAccessService().resolveRole();
      } catch (_) {
        // Se conserva el último rol válido cuando la red falla.
      }
    }

    if (!mounted) return;
    setState(() {
      if (widget.store != null) _account = account;
      if (role != null) _cloudAccessRole = role;
      _workshopDeactivatedInCloud = deactivatedInCloud;
    });
    if (deactivatedInCloud ||
        account?.accessState == WorkshopAccessState.suspended ||
        role == AdminAccessRole.workshopSuspended) {
      _announceDeactivation();
    }
  }

  Future<void> _announceDeactivation() async {
    if (_showingDeactivation || !mounted) return;
    _showingDeactivation = true;
    final contact = await DeveloperSupportContact.load();
    if (!mounted) return;
    final finished = await showWorkshopDeactivationNotice(
      context,
      supportEmail: contact.email,
      supportPhone: contact.phone,
      isStillDeactivated: () async {
        if (widget.store != null) {
          final cloudAvailable = await WorkshopRepository()
              .isAvailableForClients(widget.tenantContext.currentTenantId);
          return !cloudAvailable;
        }
        final cloudAvailable = await WorkshopRepository().isAvailableForClients(
          widget.tenantContext.currentTenantId,
        );
        return !cloudAvailable ||
            await AdminAccessService().resolveRole() ==
                AdminAccessRole.workshopSuspended;
      },
    );
    _showingDeactivation = false;
    if (finished && mounted) {
      await widget.onDeactivated();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (ApiClient.cloudEnabled) {
      if (_denied) {
        return Scaffold(body: Center(child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('No se pudo verificar tu acceso a este taller.'),
            FilledButton(onPressed: widget.onDeactivated,
              child: const Text('Volver al inicio de sesión')),
          ],
        )));
      }
      if (_verifiedUser == null ||
          _verifiedUser != ApiClient().client.auth.currentUser?.id ||
          _verifiedWorkshop != widget.tenantContext.currentTenantId) {
        return const Scaffold(body: Center(child: CircularProgressIndicator()));
      }
    }
    final account = _account;
    final cloudSuspended =
        widget.store == null &&
        (_cloudAccessRole == AdminAccessRole.workshopSuspended ||
            _workshopDeactivatedInCloud);
    final cloudExpired =
        widget.store == null &&
        _cloudAccessRole == AdminAccessRole.workshopExpired;
    final localBlocked = account != null && !account.canEnter;
    if (!cloudSuspended && !cloudExpired && !localBlocked) {
      return widget.child;
    }
    // El aviso mantiene la pantalla actual visible durante 30 segundos. Al
    // terminar se cierra la sesión y se elimina toda la pila de navegación.
    if (cloudSuspended ||
        account?.accessState == WorkshopAccessState.suspended) {
      return widget.child;
    }
    final suspended =
        cloudSuspended || account?.accessState == WorkshopAccessState.suspended;
    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          Image.asset(
            'assets/images/workshop_login_background_v1.png',
            fit: BoxFit.cover,
          ),
          const ColoredBox(color: Color(0xD9080A0D)),
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 500),
              child: Container(
                margin: const EdgeInsets.all(24),
                padding: const EdgeInsets.all(28),
                decoration: BoxDecoration(
                  color: const Color(0xF21A1D22),
                  border: Border.all(color: widget.brand.accentColor),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      suspended
                          ? Icons.block_outlined
                          : Icons.workspace_premium_outlined,
                      color: widget.brand.accentColor,
                      size: 48,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      suspended ? 'Acceso suspendido' : 'Prueba finalizada',
                      style: const TextStyle(
                        fontSize: 26,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      suspended
                          ? 'El propietario de la plataforma debe reactivar este taller.'
                          : 'El tiempo de prueba de este taller venció. Tus datos siguen protegidos, pero el administrador no puede continuar hasta activar el acceso permanentemente.',
                      textAlign: TextAlign.center,
                      style: const TextStyle(height: 1.45),
                    ),
                    const SizedBox(height: 22),
                    if (!suspended) ...[
                      const Text(
                        'Comunícate con el desarrollador del software para activar el taller:',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Correo: ${_supportContact.email}',
                        textAlign: TextAlign.center,
                      ),
                      if (_supportContact.phone.trim().isNotEmpty)
                        Text(
                          'Teléfono: ${_supportContact.phone.trim()}',
                          textAlign: TextAlign.center,
                        ),
                      const SizedBox(height: 18),
                      OutlinedButton.icon(
                        onPressed: _requestMoreTime,
                        icon: const Icon(Icons.more_time_rounded),
                        label: const Text('Solicitar más tiempo de prueba'),
                      ),
                      const SizedBox(height: 10),
                    ],
                    FilledButton.icon(
                      onPressed: () => showDialog<void>(
                        context: context,
                        builder: (dialogContext) => AlertDialog(
                          icon: const Icon(Icons.payments_outlined),
                          title: const Text('Activación definitiva'),
                          content: const Text(
                            'La cuenta está lista para conectarse a la pasarela de pagos. '
                            'Hasta configurar el proveedor, solicita al propietario la activación manual después del pago.',
                          ),
                          actions: [
                            FilledButton(
                              onPressed: () => Navigator.pop(dialogContext),
                              child: const Text('Entendido'),
                            ),
                          ],
                        ),
                      ),
                      icon: const Icon(Icons.payments_outlined),
                      label: const Text('Activar acceso definitivo'),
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

  Future<void> _requestMoreTime() async {
    var requestedDays = 1;
    final reason = TextEditingController();
    final sent = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          icon: Icon(Icons.more_time_rounded, color: widget.brand.accentColor),
          title: const Text('Solicitar más tiempo'),
          content: SizedBox(
            width: 440,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'La solicitud llegará al propietario. Tu taller y toda su '
                  'información permanecerán guardados mientras esperas.',
                ),
                const SizedBox(height: 16),
                DropdownButtonFormField<int>(
                  initialValue: requestedDays,
                  decoration: const InputDecoration(
                    labelText: 'Tiempo solicitado',
                    prefixIcon: Icon(Icons.calendar_month_outlined),
                  ),
                  items: const [
                    DropdownMenuItem(value: 1, child: Text('1 día')),
                    DropdownMenuItem(value: 3, child: Text('3 días')),
                    DropdownMenuItem(value: 7, child: Text('7 días')),
                    DropdownMenuItem(value: 14, child: Text('14 días')),
                    DropdownMenuItem(value: 30, child: Text('30 días')),
                  ],
                  onChanged: (value) {
                    if (value != null) {
                      setDialogState(() => requestedDays = value);
                    }
                  },
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: reason,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: '¿Por qué necesitas más tiempo?',
                    hintText:
                        'Cuéntanos qué funciones deseas terminar de probar',
                    prefixIcon: Icon(Icons.edit_note_outlined),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancelar'),
            ),
            FilledButton.icon(
              onPressed: () {
                if (reason.text.trim().length < 8) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Explica un poco más el motivo.'),
                    ),
                  );
                  return;
                }
                Navigator.pop(dialogContext, true);
              },
              icon: const Icon(Icons.send_outlined),
              label: const Text('Enviar solicitud'),
            ),
          ],
        ),
      ),
    );
    final requestReason = reason.text.trim();
    reason.dispose();
    if (sent != true || !mounted) return;

    String? error;
    if (widget.store != null) {
      error = await widget.store!.requestTrialExtension(
        requestedDays: requestedDays,
        reason: requestReason,
      );
    } else {
      try {
        final workshopId = widget.tenantContext.currentTenantId;
        if (workshopId.isEmpty) {
          throw StateError('No hay un taller activo.');
        }
        await _trialExtensionService.request(
          workshopId: workshopId,
          requestedDays: requestedDays,
          reason: requestReason,
        );
      } catch (_) {
        error = 'No fue posible enviar la solicitud.';
      }
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          error ??
              'Solicitud enviada. El propietario decidirá si aprueba el tiempo adicional.',
        ),
      ),
    );
  }
}

class _DashboardScaffold extends StatefulWidget {
  const _DashboardScaffold({
    required this.brand,
    required this.brandController,
    required this.tenantContext,
    required this.title,
    required this.greeting,
    required this.workshopId,
    required this.items,
    this.localAdminStore,
    required this.onLogout,
  });

  final WorkshopBrand brand;
  final WorkshopBrandController brandController;
  final TenantContext tenantContext;
  final String title;
  final String greeting;
  final String workshopId;
  final List<(IconData, String, String)> items;
  final LocalWorkshopAdminStore? localAdminStore;
  final VoidCallback onLogout;

  @override
  State<_DashboardScaffold> createState() => _DashboardScaffoldState();
}

class _DashboardScaffoldState extends State<_DashboardScaffold> {
  static const _sections = [
    (Icons.dashboard_rounded, 'Resumen', 'Vista general del taller'),
    (Icons.calendar_month_rounded, 'Agenda', 'Citas y estado de servicios'),
    (
      Icons.build_circle_rounded,
      'Servicio técnico',
      'Seguimiento de motos dentro del taller',
    ),
    (Icons.forum_rounded, 'Chat', 'Conversaciones con clientes'),
    (Icons.groups_2_rounded, 'Clientes', 'Directorio e historial'),
    (Icons.engineering_rounded, 'Mecánicos', 'Equipo y disponibilidad'),
    (Icons.category_rounded, 'Repuestos', 'Catálogo publicado para clientes'),
    (
      Icons.point_of_sale_rounded,
      'Ventas',
      'Ventas locales, virtuales y facturas',
    ),
    (Icons.inventory_2_rounded, 'Inventario', 'Existencias y movimientos'),
    (Icons.star_rounded, 'Calificaciones', 'Experiencia del cliente'),
  ];

  final _preferencesStore = const WorkshopDashboardPreferencesStore();
  WorkshopDashboardPreferences _preferences =
      const WorkshopDashboardPreferences();
  int _selected = 0;
  int _refreshToken = 0;
  bool _refreshing = false;
  bool _workshopOpen = true;
  String? _pendingChatConversationId;

  WorkshopBrand get brand => widget.brand;

  @override
  void initState() {
    super.initState();
    _loadPreferences();
    _loadWorkshopAvailability();
  }

  Future<void> _loadWorkshopAvailability() async {
    try {
      final open = await WorkshopRepository().isPubliclyOpen(widget.workshopId);
      if (mounted) setState(() => _workshopOpen = open);
    } catch (_) {
      // La administración local continúa disponible sin red.
    }
  }

  Future<void> _toggleWorkshopAvailability() async {
    final nextOpen = !_workshopOpen;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: Icon(
          nextOpen ? Icons.storefront_rounded : Icons.storefront_outlined,
        ),
        title: Text(
          nextOpen ? '¿Abrir taller al público?' : '¿Cerrar taller al público?',
        ),
        content: Text(
          nextOpen
              ? 'Los clientes volverán a encontrar el taller y podrán solicitar servicios.'
              : 'Los clientes dejarán de encontrarlo temporalmente. No se borrarán citas, ventas, inventario ni chats.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(nextOpen ? 'Abrir taller' : 'Cerrar taller'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await WorkshopRepository().setPublicAvailability(
        widget.workshopId,
        open: nextOpen,
      );
      if (!mounted) return;
      setState(() => _workshopOpen = nextOpen);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            nextOpen
                ? 'Taller abierto al público.'
                : 'Taller cerrado al público.',
          ),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No se pudo cambiar el estado del taller.'),
        ),
      );
    }
  }

  Future<void> _loadPreferences() async {
    final value = await _preferencesStore.load(widget.workshopId);
    if (mounted) setState(() => _preferences = value);
  }

  Future<void> _refreshFromCloud() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    // No se cambia la llave de la sección: recrearla cerraba formularios,
    // borraba filtros de Repuestos y devolvía el scroll al inicio.
    // Los paneles escuchan este notifier y vuelven a consultar sin perder su
    // estado de navegación.
    CommerceStore.revision.value++;
    await Future<void>.delayed(const Duration(milliseconds: 350));
    if (!mounted) return;
    setState(() => _refreshing = false);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Datos actualizados desde la nube.')),
    );
  }

  Future<void> _openPersonalization() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AdminCustomizationScreen(
          brandController: widget.brandController,
          tenantContext: widget.tenantContext,
        ),
      ),
    );
    await _loadPreferences();
  }

  Future<void> _openAccessSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => CredentialSettingsScreen(
          brand: brand,
          localAdminStore: widget.localAdminStore,
          passwordOnly: true,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(
      context,
    ).copyWith(textScaler: TextScaler.linear(_preferences.textScale));
    return PopScope<void>(
      // La primera pulsación regresa al resumen; desde allí vuelve a la
      // pantalla anterior (acceso o selección), sin cerrar la aplicación.
      canPop: _selected == 0 && Navigator.of(context).canPop(),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selected != 0) {
          setState(() {
            _selected = 0;
            _pendingChatConversationId = null;
          });
        }
      },
      child: MediaQuery(
        data: media,
        child: Scaffold(
          appBar: AppBar(
            backgroundColor: const Color(0xFF151619),
            automaticallyImplyLeading: false,
            // Los módulos del taller no son rutas externas: esta flecha siempre
            // devuelve al resumen del mismo taller.
            leading: _selected == 0
                ? null
                : IconButton(
                    tooltip: 'Volver al resumen del taller',
                    onPressed: () => setState(() {
                      _selected = 0;
                      _pendingChatConversationId = null;
                    }),
                    icon: const Icon(Icons.arrow_back_rounded),
                  ),
            title: Row(
              children: [
                SizedBox.square(
                  dimension: 36,
                  child: brand.hasCustomLogo
                      ? ClipRRect(
                          borderRadius: BorderRadius.circular(10),
                          child: Image.memory(
                            brand.customLogoBytes!,
                            fit: BoxFit.cover,
                          ),
                        )
                      : DecoratedBox(
                          decoration: BoxDecoration(
                            color: brand.accentColor.withValues(alpha: .15),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Icon(brand.logoIcon, color: brand.accentColor),
                        ),
                ),
                const SizedBox(width: 10),
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        brand.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w900),
                      ),
                      const Text(
                        'Centro operativo',
                        style: TextStyle(
                          color: Color(0xFF9EA3AA),
                          fontSize: 10,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            actions: [
              IconButton(
                tooltip: 'Actualizar datos desde la nube',
                onPressed: _refreshing ? null : _refreshFromCloud,
                icon: _refreshing
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh_rounded),
              ),
              AppNotificationsButton(
                color: brand.accentColor,
                onOpen: (notification) {
                  final type = notification['type']?.toString() ?? '';
                  setState(() {
                    if (type == 'chat_message') {
                      _selected = 3;
                      _pendingChatConversationId = notification['reference_id']
                          ?.toString();
                    } else if (type.contains('appointment') ||
                        type.contains('cita')) {
                      _selected = 1;
                    } else if (type.contains('rating') ||
                        type.contains('calificacion')) {
                      _selected = 9;
                    } else if (type.contains('sale') ||
                        type.contains('product')) {
                      _selected = 7;
                    }
                  });
                },
              ),
              IconButton(
                tooltip: 'Personalización del taller',
                onPressed: _openPersonalization,
                icon: const Icon(Icons.palette_outlined),
              ),
              IconButton(
                tooltip: 'Configuración de acceso',
                onPressed: _openAccessSettings,
                icon: const Icon(Icons.settings_outlined),
              ),
              PopupMenuButton<String>(
                tooltip: 'Cuenta del administrador',
                icon: const Icon(Icons.account_circle_outlined),
                onSelected: (value) {
                  if (value == 'logout') _confirmLogout();
                  if (value == 'availability') _toggleWorkshopAvailability();
                },
                itemBuilder: (_) => [
                  PopupMenuItem(
                    value: 'availability',
                    child: ListTile(
                      leading: Icon(
                        _workshopOpen
                            ? Icons.storefront_outlined
                            : Icons.storefront_rounded,
                      ),
                      title: Text(
                        _workshopOpen
                            ? 'Cerrar taller al público'
                            : 'Abrir taller al público',
                      ),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'logout',
                    child: ListTile(
                      leading: Icon(Icons.logout_rounded),
                      title: Text('Cerrar sesión'),
                    ),
                  ),
                ],
              ),
              const SizedBox(width: 8),
            ],
          ),
          body: Stack(
            fit: StackFit.expand,
            children: [
              Opacity(
                opacity: .34,
                child: Image.asset(
                  'assets/images/workshop_login_background_v1.png',
                  fit: BoxFit.cover,
                ),
              ),
              const ColoredBox(color: Color(0xAA080A0D)),
              if (_preferences.brightness < 1)
                ColoredBox(
                  color: Colors.black.withValues(
                    // El rango anterior apenas se percibía en el fondo oscuro.
                    alpha: ((1 - _preferences.brightness) * 1.55).clamp(0, .42),
                  ),
                )
              else if (_preferences.brightness > 1)
                ColoredBox(
                  color: Colors.white.withValues(
                    alpha: ((_preferences.brightness - 1) * .72).clamp(0, .14),
                  ),
                ),
              SafeArea(
                top: false,
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final desktop = constraints.maxWidth >= 980;
                    return Row(
                      children: [
                        if (desktop)
                          _WorkshopNavigation(
                            brand: brand,
                            selected: _selected,
                            sections: _sections,
                            onSelected: (index) =>
                                setState(() => _selected = index),
                          ),
                        Expanded(
                          child: Column(
                            children: [
                              if (!desktop)
                                _CompactWorkshopNavigation(
                                  brand: brand,
                                  selected: _selected,
                                  sections: _sections,
                                  onSelected: (index) =>
                                      setState(() => _selected = index),
                                ),
                              Expanded(child: _selectedPage()),
                            ],
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _confirmLogout() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: const Icon(Icons.logout_rounded),
        title: const Text('¿Cerrar sesión?'),
        content: const Text(
          'Podrás volver a entrar con tu usuario y contraseña. Los datos del taller permanecerán guardados.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Cerrar sesión'),
          ),
        ],
      ),
    );
    if (confirmed == true) widget.onLogout();
  }

  Widget _selectedPage() {
    final content = switch (_selected) {
      0 => _WorkshopOverview(
        workshopId: widget.workshopId,
        brand: brand,
        greeting: widget.greeting,
        localAdminStore: widget.localAdminStore,
        onOpenSection: (index) => setState(() => _selected = index),
        onPersonalization: _openPersonalization,
      ),
      1 => _WorkshopAgendaPanel(
        workshopId: widget.workshopId,
        brand: brand,
        onOpenTechnical: () => setState(() => _selected = 2),
      ),
      2 => _WorkshopServicePanel(workshopId: widget.workshopId, brand: brand),
      3 => _WorkshopChatPanel(
        workshopId: widget.workshopId,
        brand: brand,
        initialConversationId: _pendingChatConversationId,
        onInitialConversationOpened: () =>
            setState(() => _pendingChatConversationId = null),
      ),
      4 => _WorkshopClientsPanel(workshopId: widget.workshopId, brand: brand),
      5 => _WorkshopMechanicsPanel(workshopId: widget.workshopId, brand: brand),
      6 => _WorkshopCommercePanel(
        workshopId: widget.workshopId,
        brand: brand,
        catalogOnly: true,
      ),
      7 => _WorkshopCommercePanel(
        workshopId: widget.workshopId,
        brand: brand,
        salesOnly: true,
      ),
      8 => _WorkshopCommercePanel(workshopId: widget.workshopId, brand: brand),
      _ => _WorkshopFeedbackPanel(workshopId: widget.workshopId, brand: brand),
    };
    final padding = _preferences.compactMode ? 14.0 : 24.0;
    // El contenido recibe siempre un ancho concreto. Center + ConstrainedBox
    // dentro del scroll dejaba el ancho sin resolver en pantallas grandes y
    // algunos textos de Agenda se reducían a una letra por línea.
    return LayoutBuilder(
      builder: (context, viewport) {
        final pageWidth = math.min(1380.0, viewport.maxWidth - padding * 2);
        return SingleChildScrollView(
          padding: EdgeInsets.all(padding),
          child: Center(
            child: SizedBox(
              width: pageWidth.clamp(0.0, 1380.0),
              child: KeyedSubtree(
                key: ValueKey('section-$_selected-refresh-$_refreshToken'),
                child: content,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _WorkshopNavigation extends StatelessWidget {
  const _WorkshopNavigation({
    required this.brand,
    required this.selected,
    required this.sections,
    required this.onSelected,
  });

  final WorkshopBrand brand;
  final int selected;
  final List<(IconData, String, String)> sections;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) => Container(
    width: 244,
    decoration: BoxDecoration(
      color: const Color(0xF015171B),
      border: Border(
        right: BorderSide(color: Colors.white.withValues(alpha: .08)),
      ),
    ),
    child: Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 17, 16, 8),
          child: Row(
            children: [
              SizedBox.square(
                dimension: 43,
                child: brand.hasCustomLogo
                    ? ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: Image.memory(
                          brand.customLogoBytes!,
                          fit: BoxFit.cover,
                        ),
                      )
                    : DecoratedBox(
                        decoration: BoxDecoration(
                          color: brand.accentColor.withValues(alpha: .16),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(brand.logoIcon, color: brand.accentColor),
                      ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      brand.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    const Text(
                      'Taller de motocicletas',
                      style: TextStyle(color: Color(0xFFAEB3BA), fontSize: 11),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: Colors.white.withValues(alpha: .08)),
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 18, 18, 10),
          child: Row(
            children: [
              Container(
                width: 4,
                height: 32,
                decoration: BoxDecoration(
                  color: brand.accentColor,
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              const SizedBox(width: 10),
              const Expanded(
                child: Text(
                  'GESTIÓN DEL TALLER',
                  style: TextStyle(
                    color: Color(0xFFAEB3BA),
                    fontSize: 11,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 1.1,
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            itemCount: sections.length,
            itemBuilder: (_, index) {
              final active = index == selected;
              final section = sections[index];
              return Padding(
                padding: const EdgeInsets.only(bottom: 5),
                child: Material(
                  color: active
                      ? brand.accentColor.withValues(alpha: .17)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(14),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () => onSelected(index),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 11,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            section.$1,
                            color: active
                                ? brand.accentColor
                                : const Color(0xFFB7BCC3),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  section.$2,
                                  style: TextStyle(
                                    fontWeight: FontWeight.w900,
                                    color: active
                                        ? Colors.white
                                        : const Color(0xFFD1D4D8),
                                  ),
                                ),
                                Text(
                                  section.$3,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Color(0xFF838990),
                                    fontSize: 10,
                                  ),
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
            },
          ),
        ),
        const SizedBox(height: 10),
      ],
    ),
  );
}

class _CompactWorkshopNavigation extends StatelessWidget {
  const _CompactWorkshopNavigation({
    required this.brand,
    required this.selected,
    required this.sections,
    required this.onSelected,
  });

  final WorkshopBrand brand;
  final int selected;
  final List<(IconData, String, String)> sections;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) => Container(
    height: 70,
    color: const Color(0xF015171B),
    child: ListView.separated(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      scrollDirection: Axis.horizontal,
      itemCount: sections.length,
      separatorBuilder: (_, _) => const SizedBox(width: 6),
      itemBuilder: (_, index) {
        final active = index == selected;
        return Material(
          color: active
              ? brand.accentColor.withValues(alpha: .18)
              : const Color(0xFF22252A),
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () => onSelected(index),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Row(
                children: [
                  Icon(
                    sections[index].$1,
                    color: active ? brand.accentColor : Colors.white70,
                    size: 21,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    sections[index].$2,
                    style: TextStyle(
                      fontWeight: FontWeight.w900,
                      color: active ? Colors.white : Colors.white70,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    ),
  );
}

class _WorkshopOverview extends StatefulWidget {
  const _WorkshopOverview({
    required this.workshopId,
    required this.brand,
    required this.greeting,
    required this.localAdminStore,
    required this.onOpenSection,
    required this.onPersonalization,
  });

  final String workshopId;
  final WorkshopBrand brand;
  final String greeting;
  final LocalWorkshopAdminStore? localAdminStore;
  final ValueChanged<int> onOpenSection;
  final VoidCallback onPersonalization;

  @override
  State<_WorkshopOverview> createState() => _WorkshopOverviewState();
}

class _WorkshopOverviewState extends State<_WorkshopOverview> {
  late Future<_WorkshopOverviewData> _future;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<_WorkshopOverviewData> _load() async {
    final appointments = await ClientServiceStore().listWorkshopAppointments(
      widget.workshopId,
    );
    final mechanics = await WorkshopMechanicStore().list(widget.workshopId);
    final products = await CommerceStore().listProducts(widget.workshopId);
    final orders = await CommerceStore().listOrders(
      workshopId: widget.workshopId,
    );
    final feedback = await WorkshopFeedbackStore().list(widget.workshopId);
    final activeAppointments = appointments
        .where((item) => !item.isCancelled && item.serviceStage != 'Entregada')
        .toList();
    final clientIds = appointments
        .map((item) => item.clientId)
        .where((id) => id.isNotEmpty)
        .toSet();
    final paidOrders = orders.where((order) => order.paid).toList();
    final salesCents = paidOrders.fold<int>(
      0,
      (total, order) => total + order.workshopNetBeforeGatewayCents,
    );
    final rating = feedback.isEmpty
        ? 0.0
        : feedback.fold<int>(0, (total, item) => total + item.rating) /
              feedback.length;
    activeAppointments.sort((a, b) => a.startsAt.compareTo(b.startsAt));
    return _WorkshopOverviewData(
      activeAppointments: activeAppointments,
      mechanics: mechanics.length,
      availableMechanics: mechanics.where((item) => item.available).length,
      products: products.length,
      lowStock: products.where((item) => item.stock <= 3).length,
      clients: clientIds.length,
      pendingOrders: orders
          .where(
            (order) =>
                order.status == CommerceOrderStatus.paid ||
                order.status == CommerceOrderStatus.preparing ||
                order.status == CommerceOrderStatus.readyForPickup,
          )
          .length,
      salesCents: salesCents,
      rating: rating,
      ratingCount: feedback.length,
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<_WorkshopOverviewData>(
    future: _future,
    builder: (context, snapshot) {
      final data = snapshot.data ?? const _WorkshopOverviewData();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.greeting,
                      style: const TextStyle(
                        fontSize: 30,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Este es el estado actual de ${widget.brand.name}.',
                      style: const TextStyle(color: Color(0xFFADB2B9)),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          if (widget.localAdminStore != null)
            FutureBuilder<LocalWorkshopAdminAccount?>(
              future: widget.localAdminStore!.loadAccount(),
              builder: (context, accountSnapshot) {
                final account = accountSnapshot.data;
                if (account == null ||
                    account.accessState != WorkshopAccessState.trial) {
                  return const SizedBox.shrink();
                }
                return _TrialBanner(
                  brand: widget.brand,
                  remaining: account.trialRemaining,
                );
              },
            ),
          LayoutBuilder(
            builder: (context, constraints) {
              final columns = constraints.maxWidth >= 1120
                  ? 4
                  : constraints.maxWidth >= 620
                  ? 2
                  : 1;
              final cards = [
                _OverviewMetric(
                  icon: Icons.event_available_rounded,
                  label: 'Servicios activos',
                  value: '${data.activeAppointments.length}',
                  detail: 'Citas y motos en proceso',
                  color: widget.brand.accentColor,
                  onTap: () => widget.onOpenSection(1),
                ),
                _OverviewMetric(
                  icon: Icons.payments_rounded,
                  label: 'Ventas netas',
                  value: commerceMoney(data.salesCents),
                  detail: '${data.pendingOrders} pedidos por atender',
                  color: const Color(0xFF20C77A),
                  onTap: () => widget.onOpenSection(7),
                ),
                _OverviewMetric(
                  icon: Icons.groups_2_rounded,
                  label: 'Clientes',
                  value: '${data.clients}',
                  detail: 'Con historial en este taller',
                  color: const Color(0xFF4AA8FF),
                  onTap: () => widget.onOpenSection(4),
                ),
                _OverviewMetric(
                  icon: Icons.star_rounded,
                  label: 'Calificación',
                  value: data.ratingCount == 0
                      ? 'Sin datos'
                      : data.rating.toStringAsFixed(1),
                  detail: '${data.ratingCount} opiniones recibidas',
                  color: const Color(0xFFFFB020),
                  onTap: () => widget.onOpenSection(9),
                ),
              ];
              return GridView.count(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                crossAxisCount: columns,
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
                childAspectRatio: columns == 1 ? 2.7 : 2.15,
                children: cards,
              );
            },
          ),
          const SizedBox(height: 20),
          LayoutBuilder(
            builder: (context, constraints) {
              final operational = _OperationsSummary(
                brand: widget.brand,
                data: data,
                onOpenSection: widget.onOpenSection,
              );
              final quickActions = _QuickActions(
                brand: widget.brand,
                onOpenSection: widget.onOpenSection,
                onPersonalization: widget.onPersonalization,
              );
              if (constraints.maxWidth < 820) {
                return Column(
                  children: [
                    operational,
                    const SizedBox(height: 16),
                    quickActions,
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(flex: 3, child: operational),
                  const SizedBox(width: 16),
                  Expanded(flex: 2, child: quickActions),
                ],
              );
            },
          ),
        ],
      );
    },
  );
}

class _TrialBanner extends StatelessWidget {
  const _TrialBanner({required this.brand, required this.remaining});
  final WorkshopBrand brand;
  final Duration remaining;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    margin: const EdgeInsets.only(bottom: 18),
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: brand.accentColor.withValues(alpha: .12),
      border: Border.all(color: brand.accentColor.withValues(alpha: .55)),
      borderRadius: BorderRadius.circular(16),
    ),
    child: Row(
      children: [
        Icon(Icons.schedule_rounded, color: brand.accentColor),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            'Prueba activa: ${remaining.inHours} h ${remaining.inMinutes % 60} min restantes. Toda tu información permanecerá protegida.',
            style: const TextStyle(fontWeight: FontWeight.w800),
          ),
        ),
      ],
    ),
  );
}

class _OverviewMetric extends StatelessWidget {
  const _OverviewMetric({
    required this.icon,
    required this.label,
    required this.value,
    required this.detail,
    required this.color,
    required this.onTap,
  });
  final IconData icon;
  final String label;
  final String value;
  final String detail;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
    color: const Color(0xEE1B1E23),
    borderRadius: BorderRadius.circular(18),
    child: InkWell(
      borderRadius: BorderRadius.circular(18),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: Colors.white.withValues(alpha: .09)),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: color.withValues(alpha: .14),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Icon(icon, color: color),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: const TextStyle(color: Color(0xFFADB2B9))),
                  Text(
                    value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                  Text(
                    detail,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFF858B93),
                      fontSize: 11,
                    ),
                  ),
                ],
              ),
            ),
            const Icon(Icons.chevron_right_rounded, color: Color(0xFF737981)),
          ],
        ),
      ),
    ),
  );
}

class _OperationsSummary extends StatelessWidget {
  const _OperationsSummary({
    required this.brand,
    required this.data,
    required this.onOpenSection,
  });
  final WorkshopBrand brand;
  final _WorkshopOverviewData data;
  final ValueChanged<int> onOpenSection;

  @override
  Widget build(BuildContext context) => _DashboardSurface(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _DashboardSectionHeader(
          icon: Icons.monitor_heart_outlined,
          title: 'Operación del taller',
          subtitle: 'Información sincronizada con tus clientes',
          color: brand.accentColor,
        ),
        const SizedBox(height: 16),
        _OperationRow(
          icon: Icons.engineering_rounded,
          title: 'Mecánicos disponibles',
          value: '${data.availableMechanics} de ${data.mechanics}',
          color: const Color(0xFF4AA8FF),
          onTap: () => onOpenSection(5),
        ),
        _OperationRow(
          icon: Icons.inventory_2_outlined,
          title: 'Repuestos publicados',
          value: '${data.products}',
          color: brand.accentColor,
          onTap: () => onOpenSection(6),
        ),
        _OperationRow(
          icon: Icons.warning_amber_rounded,
          title: 'Productos con bajo stock',
          value: '${data.lowStock}',
          color: const Color(0xFFFFB020),
          onTap: () => onOpenSection(8),
        ),
        _OperationRow(
          icon: Icons.forum_outlined,
          title: 'Chat conectado',
          value: 'Disponible',
          color: const Color(0xFF20C77A),
          onTap: () => onOpenSection(3),
        ),
      ],
    ),
  );
}

class _QuickActions extends StatelessWidget {
  const _QuickActions({
    required this.brand,
    required this.onOpenSection,
    required this.onPersonalization,
  });
  final WorkshopBrand brand;
  final ValueChanged<int> onOpenSection;
  final VoidCallback onPersonalization;

  @override
  Widget build(BuildContext context) => _DashboardSurface(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _DashboardSectionHeader(
          icon: Icons.bolt_rounded,
          title: 'Acciones rápidas',
          subtitle: 'Gestiona lo importante en menos pasos',
          color: brand.accentColor,
        ),
        const SizedBox(height: 14),
        _QuickActionButton(
          icon: Icons.calendar_month_rounded,
          label: 'Revisar agenda',
          color: brand.accentColor,
          onTap: () => onOpenSection(1),
        ),
        _QuickActionButton(
          icon: Icons.add_box_outlined,
          label: 'Publicar repuesto',
          color: const Color(0xFF20C77A),
          onTap: () => onOpenSection(6),
        ),
        _QuickActionButton(
          icon: Icons.person_add_alt_1_rounded,
          label: 'Agregar mecánico',
          color: const Color(0xFF4AA8FF),
          onTap: () => onOpenSection(5),
        ),
        _QuickActionButton(
          icon: Icons.palette_outlined,
          label: 'Personalizar mi taller',
          color: const Color(0xFFB071FF),
          onTap: onPersonalization,
        ),
      ],
    ),
  );
}

class _DashboardSurface extends StatelessWidget {
  const _DashboardSurface({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(18),
    decoration: BoxDecoration(
      color: const Color(0xEE1B1E23),
      borderRadius: BorderRadius.circular(20),
      border: Border.all(color: Colors.white.withValues(alpha: .09)),
    ),
    child: child,
  );
}

class _DashboardSectionHeader extends StatelessWidget {
  const _DashboardSectionHeader({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.color,
  });
  final IconData icon;
  final String title;
  final String subtitle;
  final Color color;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Icon(icon, color: color),
      const SizedBox(width: 10),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: const TextStyle(fontWeight: FontWeight.w900)),
            Text(
              subtitle,
              style: const TextStyle(color: Color(0xFF8F959D), fontSize: 11),
            ),
          ],
        ),
      ),
    ],
  );
}

class _OperationRow extends StatelessWidget {
  const _OperationRow({
    required this.icon,
    required this.title,
    required this.value,
    required this.color,
    required this.onTap,
  });
  final IconData icon;
  final String title;
  final String value;
  final Color color;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) => ListTile(
    contentPadding: EdgeInsets.zero,
    dense: true,
    onTap: onTap,
    leading: CircleAvatar(
      backgroundColor: color.withValues(alpha: .13),
      child: Icon(icon, color: color, size: 20),
    ),
    title: Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
    trailing: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          style: TextStyle(color: color, fontWeight: FontWeight.w900),
        ),
        const SizedBox(width: 4),
        const Icon(Icons.chevron_right_rounded, size: 18),
      ],
    ),
  );
}

class _QuickActionButton extends StatelessWidget {
  const _QuickActionButton({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: OutlinedButton.icon(
      onPressed: onTap,
      style: OutlinedButton.styleFrom(
        minimumSize: const Size.fromHeight(46),
        alignment: Alignment.centerLeft,
        side: BorderSide(color: color.withValues(alpha: .5)),
        foregroundColor: Colors.white,
      ),
      icon: Icon(icon, color: color),
      label: Text(label, style: const TextStyle(fontWeight: FontWeight.w800)),
    ),
  );
}

class _WorkshopOverviewData {
  const _WorkshopOverviewData({
    this.activeAppointments = const [],
    this.mechanics = 0,
    this.availableMechanics = 0,
    this.products = 0,
    this.lowStock = 0,
    this.clients = 0,
    this.pendingOrders = 0,
    this.salesCents = 0,
    this.rating = 0,
    this.ratingCount = 0,
  });
  final List<ClientAppointment> activeAppointments;
  final int mechanics;
  final int availableMechanics;
  final int products;
  final int lowStock;
  final int clients;
  final int pendingOrders;
  final int salesCents;
  final double rating;
  final int ratingCount;
}

class _WorkshopAgendaPanel extends StatefulWidget {
  const _WorkshopAgendaPanel({
    required this.workshopId,
    required this.brand,
    required this.onOpenTechnical,
  });

  final String workshopId;
  final WorkshopBrand brand;
  final VoidCallback onOpenTechnical;

  @override
  State<_WorkshopAgendaPanel> createState() => _WorkshopAgendaPanelState();
}

class _WorkshopAgendaPanelState extends State<_WorkshopAgendaPanel> {
  final _store = ClientServiceStore();
  final _search = TextEditingController();
  List<ClientAppointment> _items = const [];
  List<ClientAppointment> _allItems = const [];
  Map<String, ClientMotorcycle> _motorcyclesById = const {};
  Workshop? _workshop;
  String _filter = 'Todas';
  String? _selectedId;
  Timer? _refreshTimer;
  RealtimeChannel? _appointmentsChannel;

  @override
  void initState() {
    super.initState();
    ClientServiceStore.revision.addListener(_load);
    _search.addListener(() => setState(() {}));
    _load();
    _listenForAppointmentChanges();
    // Mantiene la agenda sincronizada aunque la cita haya sido creada desde
    // otro celular. Las finalizadas no vuelven a la agenda operativa.
    _refreshTimer = Timer.periodic(const Duration(seconds: 12), (_) => _load());
  }

  @override
  void dispose() {
    ClientServiceStore.revision.removeListener(_load);
    _refreshTimer?.cancel();
    if (_appointmentsChannel != null) {
      ApiClient().client.removeChannel(_appointmentsChannel!);
    }
    _search.dispose();
    super.dispose();
  }

  void _listenForAppointmentChanges() {
    if (!ApiClient.cloudEnabled || widget.workshopId.isEmpty) return;
    _appointmentsChannel = ApiClient().client
        .channel('agenda-appointments-${widget.workshopId}')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'appointments',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'workshop_id',
            value: widget.workshopId,
          ),
          callback: (_) {
            if (mounted) _load();
          },
        )
        .subscribe();
  }

  Future<void> _load() async {
    Workshop? workshop;
    try {
      final managed = await WorkshopRepository().listManaged();
      workshop = managed
          .where((item) => item.id == widget.workshopId)
          .firstOrNull;
    } catch (_) {}
    final all = await _store.listWorkshopAppointments(widget.workshopId);
    final clientIds = all
        .map((item) => item.clientId)
        .where((id) => id.isNotEmpty)
        .toSet()
        .toList(growable: false);
    final motorcycleGroups = await Future.wait(
      clientIds.map((id) => _store.listMotorcycles(widget.workshopId, id)),
    );
    if (!mounted) return;
    final items = all.where((item) => item.isOpen).toList()
      ..sort((a, b) => a.startsAt.compareTo(b.startsAt));
    setState(() {
      _items = items;
      _allItems = all;
      _motorcyclesById = {
        for (final group in motorcycleGroups)
          for (final motorcycle in group) motorcycle.id: motorcycle,
      };
      _workshop = workshop ?? _workshop;
      _selectedId ??= items.isEmpty ? null : items.first.id;
      if (!items.any((item) => item.id == _selectedId)) {
        _selectedId = items.isEmpty ? null : items.first.id;
      }
    });
  }

  List<ClientAppointment> get _visible {
    final query = _search.text.trim().toLowerCase();
    return _items.where((item) {
      final matchFilter = switch (_filter) {
        'Solicitadas' => item.status == 'Solicitada',
        'Aceptadas' => item.serviceStage == 'Cita aceptada',
        'En proceso' => item.status == 'En proceso',
        _ => true,
      };
      final source =
          '${item.clientName} ${item.motorcycleName} ${item.serviceType} ${item.clientPhone}'
              .toLowerCase();
      return matchFilter && (query.isEmpty || source.contains(query));
    }).toList();
  }

  ClientAppointment? get _selected {
    for (final item in _items) {
      if (item.id == _selectedId) return item;
    }
    return _items.isEmpty ? null : _items.first;
  }

  Future<void> _accept(ClientAppointment item) async {
    await _store.decideAppointment(item, accept: true);
    await _load();
  }

  Future<void> _openReceptionConfiguration() async {
    var workshop = _workshop;
    if (workshop == null) {
      final managed = await WorkshopRepository().listManaged();
      workshop = managed
          .where((item) => item.id == widget.workshopId)
          .firstOrNull;
    }
    if (workshop == null || !mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No fue posible cargar la configuración del taller.'),
        ),
      );
      return;
    }
    final draft = Map<String, dynamic>.from(
      jsonDecode(jsonEncode(workshop.openingHours)) as Map,
    );
    const days = <String, String>{
      'monday': 'Lunes',
      'tuesday': 'Martes',
      'wednesday': 'Miércoles',
      'thursday': 'Jueves',
      'friday': 'Viernes',
      'saturday': 'Sábado',
      'sunday': 'Domingo',
    };
    for (final key in days.keys) {
      draft[key] = Map<String, dynamic>.from(
        draft[key] as Map? ?? {'open': '08:00', 'close': '18:00'},
      );
    }
    final reception = Map<String, dynamic>.from(
      draft['reception'] as Map? ?? const {},
    );
    final morningCapacity = TextEditingController(
      text: (reception['morningCapacity'] ?? 3).toString(),
    );
    final afternoonCapacity = TextEditingController(
      text: (reception['afternoonCapacity'] ?? 3).toString(),
    );
    final blockedDates = List<String>.from(
      reception['blockedDates'] as List? ?? const [],
    );
    var rapidServiceEnabled = reception['rapidServiceEnabled'] != false;
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF171D24),
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheet) => SafeArea(
          child: DraggableScrollableSheet(
            expand: false,
            initialChildSize: .9,
            minChildSize: .6,
            maxChildSize: .96,
            builder: (context, scroll) => ListView(
              controller: scroll,
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 26),
              children: [
                const Center(
                  child: SizedBox(width: 42, child: Divider(thickness: 4)),
                ),
                const SizedBox(height: 10),
                const Text(
                  'Horarios y cupos de recepción',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 4),
                const Text(
                  'El cliente solo verá los días y franjas que habilites. Estos cupos son para recibir motos, no para prometer la duración de una reparación.',
                  style: TextStyle(color: Color(0xFFB7C0C9)),
                ),
                const SizedBox(height: 18),
                const Text(
                  'DÍAS Y HORARIO DE ATENCIÓN',
                  style: TextStyle(fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 8),
                for (final entry in days.entries)
                  _ReceptionDaySetting(
                    label: entry.value,
                    schedule: Map<String, dynamic>.from(
                      draft[entry.key] as Map,
                    ),
                    onChanged: (value) =>
                        setSheet(() => draft[entry.key] = value),
                  ),
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: const Color(0xFF202A30),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: const Color(0xFF3C4B52)),
                  ),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFF20C77A).withValues(alpha: .16),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: const Icon(
                          Icons.bolt_rounded,
                          color: Color(0xFF20C77A),
                        ),
                      ),
                      const SizedBox(width: 12),
                      const Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Atención rápida',
                              style: TextStyle(fontWeight: FontWeight.w900),
                            ),
                            SizedBox(height: 2),
                            Text(
                              'Permite que el cliente la solicite. El taller confirma el servicio y el tiempo.',
                              style: TextStyle(
                                color: Color(0xFFB7C0C9),
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Switch(
                        value: rapidServiceEnabled,
                        onChanged: (value) =>
                            setSheet(() => rapidServiceEnabled = value),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                const Text(
                  'CUPOS POR FRANJA',
                  style: TextStyle(fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: morningCapacity,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: 'Mañana (8:00–11:00)',
                          prefixIcon: Icon(Icons.wb_sunny_outlined),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        controller: afternoonCapacity,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: 'Tarde (1:00–4:00)',
                          prefixIcon: Icon(Icons.wb_twilight_outlined),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'FECHAS BLOQUEADAS',
                        style: TextStyle(fontWeight: FontWeight.w900),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () async {
                        final today = DateTime.now();
                        final selected = await showDatePicker(
                          context: context,
                          firstDate: DateTime(
                            today.year,
                            today.month,
                            today.day,
                          ),
                          lastDate: DateTime(today.year + 3),
                          initialDate: today,
                        );
                        if (selected == null) return;
                        final encoded =
                            '${selected.year.toString().padLeft(4, '0')}-${selected.month.toString().padLeft(2, '0')}-${selected.day.toString().padLeft(2, '0')}';
                        if (!blockedDates.contains(encoded))
                          setSheet(() => blockedDates.add(encoded));
                      },
                      icon: const Icon(Icons.block_outlined, size: 18),
                      label: const Text('Bloquear fecha'),
                    ),
                  ],
                ),
                if (blockedDates.isEmpty)
                  const Text(
                    'No hay fechas bloqueadas.',
                    style: TextStyle(color: Color(0xFF9DA8B2)),
                  )
                else
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final date in blockedDates)
                        InputChip(
                          label: Text(date),
                          onDeleted: () =>
                              setSheet(() => blockedDates.remove(date)),
                        ),
                    ],
                  ),
                const SizedBox(height: 22),
                FilledButton.icon(
                  onPressed: () => Navigator.pop(sheetContext, true),
                  icon: const Icon(Icons.save_outlined),
                  label: const Text('Guardar disponibilidad'),
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF20C77A),
                    foregroundColor: Colors.black,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (saved == true) {
      reception['morningCapacity'] = (int.tryParse(morningCapacity.text) ?? 0)
          .clamp(0, 50);
      reception['afternoonCapacity'] =
          (int.tryParse(afternoonCapacity.text) ?? 0).clamp(0, 50);
      reception['morningStart'] = '08:00';
      reception['morningEnd'] = '11:00';
      reception['afternoonStart'] = '13:00';
      reception['afternoonEnd'] = '16:00';
      reception['blockedDates'] = blockedDates;
      reception['rapidServiceEnabled'] = rapidServiceEnabled;
      draft['reception'] = reception;
      try {
        await WorkshopRepository().save(
          Workshop.fromMap(
            workshop.toMap()..['opening_hours'] = draft,
            logoUrl: workshop.logoUrl,
          ),
        );
        await _load();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Horarios y cupos actualizados.')),
          );
        }
      } catch (_) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('No fue posible guardar la disponibilidad.'),
            ),
          );
        }
      }
    }
    morningCapacity.dispose();
    afternoonCapacity.dispose();
  }

  int _count(String kind) => switch (kind) {
    'Solicitadas' => _items.where((item) => item.status == 'Solicitada').length,
    'Aceptadas' =>
      _items.where((item) => item.serviceStage == 'Cita aceptada').length,
    'En proceso' => _items.where((item) => item.status == 'En proceso').length,
    'En taller' =>
      _items.where((item) => item.serviceStage == 'Moto recibida').length,
    _ =>
      _allItems
          .where((item) => !item.isOpen || item.status == 'Completada')
          .length,
  };

  int get _receptionCapacity {
    final reception = _workshop?.openingHours['reception'];
    if (reception is! Map) return 6;
    final morning = int.tryParse('${reception['morningCapacity'] ?? 3}') ?? 3;
    final afternoon =
        int.tryParse('${reception['afternoonCapacity'] ?? 3}') ?? 3;
    return morning + afternoon;
  }

  int get _todayReceptionCount {
    final now = DateTime.now();
    return _items.where((item) {
      final sameDay =
          item.date.year == now.year &&
          item.date.month == now.month &&
          item.date.day == now.day;
      return sameDay && item.isOpen;
    }).length;
  }

  @override
  Widget build(BuildContext context) {
    final selected = _selected;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.calendar_month_rounded, color: widget.brand.accentColor),
            const SizedBox(width: 10),
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Agenda y recepción',
                    style: TextStyle(fontSize: 25, fontWeight: FontWeight.w900),
                  ),
                  Text(
                    'Gestiona cupos de recepción, horarios y solicitudes de motos.',
                    style: TextStyle(color: Color(0xFFADB2B9)),
                  ),
                  SizedBox(height: 2),
                  Text(
                    'Actualización automática · las citas atendidas pasan al historial',
                    style: TextStyle(color: Color(0xFF7F8994), fontSize: 11),
                  ),
                ],
              ),
            ),
            OutlinedButton.icon(
              onPressed: _openReceptionConfiguration,
              icon: const Icon(Icons.tune_rounded, size: 18),
              label: const Text('Horarios y cupos'),
            ),
            const SizedBox(width: 6),
            IconButton(
              onPressed: _load,
              tooltip: 'Actualizar agenda',
              icon: const Icon(Icons.refresh_rounded),
            ),
          ],
        ),
        const SizedBox(height: 18),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            _AgendaMetric(
              icon: Icons.pending_actions_rounded,
              color: const Color(0xFF9A55FF),
              value: _todayReceptionCount,
              valueText: '$_todayReceptionCount / $_receptionCapacity',
              label: 'Recepciones hoy',
            ),
            _AgendaMetric(
              icon: Icons.biotech_rounded,
              color: const Color(0xFF3A9DFF),
              value: _items
                  .where((item) => item.serviceStage == 'En diagnóstico')
                  .length,
              label: 'En diagnóstico',
            ),
            _AgendaMetric(
              icon: Icons.build_rounded,
              color: const Color(0xFF19C5C8),
              value: _items
                  .where((item) => item.serviceStage == 'En reparación')
                  .length,
              label: 'En reparación',
            ),
            _AgendaMetric(
              icon: Icons.inventory_2_rounded,
              color: const Color(0xFFFFA726),
              value: _items
                  .where((item) => item.serviceStage == 'Esperando repuesto')
                  .length,
              label: 'Esperando repuesto',
            ),
          ],
        ),
        const SizedBox(height: 18),
        LayoutBuilder(
          builder: (context, constraints) {
            final list = _agendaList();
            final detail = _agendaDetail(selected);
            if (constraints.maxWidth < 880) {
              return Column(
                children: [list, const SizedBox(height: 14), detail],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 6, child: list),
                const SizedBox(width: 14),
                Expanded(flex: 5, child: detail),
              ],
            );
          },
        ),
      ],
    );
  }

  Widget _agendaList() => Container(
    padding: const EdgeInsets.all(15),
    decoration: _agendaDecoration(),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Solicitudes de recepción',
          style: TextStyle(fontSize: 19, fontWeight: FontWeight.w900),
        ),
        const SizedBox(height: 3),
        const Text(
          'Confirma cupos de llegada; la reparación se asigna después.',
          style: TextStyle(color: Color(0xFFADB2B9), fontSize: 12),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _search,
          decoration: InputDecoration(
            hintText: 'Buscar cliente, moto o teléfono...',
            prefixIcon: const Icon(Icons.search_rounded),
            suffixIcon: _search.text.isEmpty
                ? null
                : IconButton(
                    tooltip: 'Limpiar búsqueda',
                    onPressed: _search.clear,
                    icon: const Icon(Icons.close_rounded),
                  ),
            filled: true,
            fillColor: const Color(0xFF23262B),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(16),
              borderSide: BorderSide.none,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(16),
              borderSide: const BorderSide(color: Color(0xFF3A4048)),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(16),
              borderSide: BorderSide(
                color: widget.brand.accentColor,
                width: 1.5,
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        DropdownButtonFormField<String>(
          value: _filter,
          decoration: const InputDecoration(
            prefixIcon: Icon(Icons.filter_alt_outlined),
            labelText: 'Filtrar solicitudes',
          ),
          items: const ['Todas', 'Solicitadas', 'Aceptadas', 'En proceso']
              .map(
                (value) => DropdownMenuItem(value: value, child: Text(value)),
              )
              .toList(),
          onChanged: (value) => setState(() => _filter = value ?? 'Todas'),
        ),
        const SizedBox(height: 12),
        if (_visible.isEmpty)
          const Padding(
            padding: EdgeInsets.all(22),
            child: Center(
              child: Text('No hay citas que coincidan con el filtro.'),
            ),
          )
        else
          for (final item in _visible)
            _AgendaAppointmentCard(
              item: item,
              motorcycle: _motorcyclesById[item.motorcycleId],
              accent: widget.brand.accentColor,
              selected: item.id == _selectedId,
              onTap: () => setState(() => _selectedId = item.id),
            ),
      ],
    ),
  );

  Widget _agendaDetail(ClientAppointment? item) {
    if (item == null)
      return Container(
        padding: const EdgeInsets.all(26),
        decoration: _agendaDecoration(),
        child: const Text('Selecciona una solicitud para ver su detalle.'),
      );
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: _agendaDecoration(
        borderColor: widget.brand.accentColor.withValues(alpha: .48),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Detalle de la solicitud',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900),
                ),
              ),
              _AgendaStatusChip(item: item),
            ],
          ),
          const Divider(height: 24),
          Row(
            children: [
              Container(
                width: 102,
                height: 76,
                decoration: BoxDecoration(
                  color: const Color(0xFF0D1420),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: widget.brand.accentColor.withValues(alpha: .42),
                  ),
                ),
                child: Icon(
                  Icons.two_wheeler_rounded,
                  color: widget.brand.accentColor,
                  size: 48,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.clientName.isEmpty
                          ? 'Cliente registrado'
                          : item.clientName,
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    if (item.clientPhone.isNotEmpty)
                      Text(
                        item.clientPhone,
                        style: const TextStyle(color: Color(0xFFC4C8CE)),
                      ),
                    if (item.clientEmail.isNotEmpty)
                      Text(
                        item.clientEmail,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Color(0xFFC4C8CE)),
                      ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          _AgendaDetailLine(
            icon: Icons.two_wheeler_outlined,
            label: 'Vehículo',
            value:
                _motorcyclesById[item.motorcycleId]?.displayName ??
                item.motorcycleName,
          ),
          _AgendaDetailLine(
            icon: Icons.confirmation_number_outlined,
            label: 'Placa',
            value: _motorcyclesById[item.motorcycleId]?.plate.isNotEmpty == true
                ? _motorcyclesById[item.motorcycleId]!.plate
                : 'Sin placa',
          ),
          _AgendaDetailLine(
            icon: Icons.palette_outlined,
            label: 'Color',
            value: _motorcyclesById[item.motorcycleId]?.color.isNotEmpty == true
                ? _motorcyclesById[item.motorcycleId]!.color
                : 'No registrado',
          ),
          _AgendaDetailLine(
            icon: Icons.event_outlined,
            label: 'Año',
            value: _motorcyclesById[item.motorcycleId]?.year.isNotEmpty == true
                ? _motorcyclesById[item.motorcycleId]!.year
                : 'No registrado',
          ),
          _AgendaDetailLine(
            icon: Icons.calendar_month_outlined,
            label: 'Fecha',
            value: _agendaDate(item.date),
          ),
          _AgendaDetailLine(
            icon: Icons.schedule_outlined,
            label: 'Franja de llegada',
            value: _receptionWindow(item.time),
          ),
          _AgendaDetailLine(
            icon: Icons.build_outlined,
            label: 'Servicio',
            value: item.serviceType,
          ),
          _AgendaDetailLine(
            icon: Icons.engineering_outlined,
            label: 'Mecánico',
            value: item.mechanicName.isEmpty
                ? 'Sin asignar'
                : item.mechanicName,
          ),
          const SizedBox(height: 12),
          const Text(
            'Descripción de la falla / Motivo de la cita',
            style: TextStyle(fontWeight: FontWeight.w900),
          ),
          const SizedBox(height: 5),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(11),
            decoration: BoxDecoration(
              color: const Color(0xFF20252D),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: const Color(0xFF3C4350)),
            ),
            child: Text(
              item.notes.isEmpty
                  ? 'El cliente no agregó observaciones.'
                  : item.notes,
              style: const TextStyle(color: Color(0xFFC8CDD3)),
            ),
          ),
          const SizedBox(height: 18),
          if (item.status == 'Solicitada')
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: () => _accept(item),
                icon: const Icon(Icons.check_circle_outline),
                label: const Text('Aceptar cita'),
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF20C77A),
                  foregroundColor: Colors.black,
                ),
              ),
            ),
          if (item.status != 'Solicitada')
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: widget.onOpenTechnical,
                icon: Icon(Icons.build_circle_outlined),
                label: const Text('Gestionar en Servicio técnico'),
              ),
            ),
        ],
      ),
    );
  }

  BoxDecoration _agendaDecoration({Color? borderColor}) => BoxDecoration(
    color: const Color(0xEE1A1D22),
    borderRadius: BorderRadius.circular(16),
    border: Border.all(color: borderColor ?? const Color(0xFF363B43)),
  );
}

class _ReceptionDaySetting extends StatelessWidget {
  const _ReceptionDaySetting({
    required this.label,
    required this.schedule,
    required this.onChanged,
  });

  final String label;
  final Map<String, dynamic> schedule;
  final ValueChanged<Map<String, dynamic>> onChanged;

  @override
  Widget build(BuildContext context) {
    final open = schedule['closed'] != true;
    final begins = schedule['open']?.toString() ?? '08:00';
    final ends = schedule['close']?.toString() ?? '18:00';
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      color: const Color(0xFF232B34),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Row(
          children: [
            Expanded(
              child: SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                value: open,
                onChanged: (value) {
                  final next = Map<String, dynamic>.from(schedule);
                  if (value) {
                    next.remove('closed');
                    next.putIfAbsent('open', () => '08:00');
                    next.putIfAbsent('close', () => '18:00');
                  } else {
                    next['closed'] = true;
                  }
                  onChanged(next);
                },
                title: Text(
                  label,
                  style: const TextStyle(fontWeight: FontWeight.w800),
                ),
                subtitle: Text(open ? '$begins – $ends' : 'Cerrado'),
              ),
            ),
            if (open) ...[
              TextButton(
                onPressed: () async {
                  final current = TimeOfDay(
                    hour: int.tryParse(begins.split(':').first) ?? 8,
                    minute: int.tryParse(begins.split(':').last) ?? 0,
                  );
                  final picked = await showTimePicker(
                    context: context,
                    initialTime: current,
                    helpText: 'Hora de apertura',
                  );
                  if (picked == null) return;
                  final next = Map<String, dynamic>.from(schedule)
                    ..['open'] =
                        '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
                  onChanged(next);
                },
                child: const Icon(Icons.schedule_outlined),
              ),
              TextButton(
                onPressed: () async {
                  final current = TimeOfDay(
                    hour: int.tryParse(ends.split(':').first) ?? 18,
                    minute: int.tryParse(ends.split(':').last) ?? 0,
                  );
                  final picked = await showTimePicker(
                    context: context,
                    initialTime: current,
                    helpText: 'Hora de cierre',
                  );
                  if (picked == null) return;
                  final next = Map<String, dynamic>.from(schedule)
                    ..['close'] =
                        '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
                  onChanged(next);
                },
                child: const Icon(Icons.edit_outlined),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _AgendaMetric extends StatelessWidget {
  const _AgendaMetric({
    required this.icon,
    required this.color,
    required this.value,
    required this.label,
    this.valueText,
  });
  final IconData icon;
  final Color color;
  final int value;
  final String label;
  final String? valueText;
  @override
  Widget build(BuildContext context) => Container(
    width: 168,
    padding: const EdgeInsets.all(13),
    decoration: BoxDecoration(
      color: color.withValues(alpha: .13),
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: color.withValues(alpha: .55)),
    ),
    child: Row(
      children: [
        Icon(icon, color: color),
        const SizedBox(width: 10),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              valueText ?? '$value',
              style: const TextStyle(fontSize: 23, fontWeight: FontWeight.w900),
            ),
            Text(label, style: const TextStyle(fontSize: 12)),
          ],
        ),
      ],
    ),
  );
}

class _AgendaAppointmentCard extends StatelessWidget {
  const _AgendaAppointmentCard({
    required this.item,
    required this.motorcycle,
    required this.accent,
    required this.selected,
    required this.onTap,
  });
  final ClientAppointment item;
  final ClientMotorcycle? motorcycle;
  final Color accent;
  final bool selected;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 9),
    child: Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Ink(
          padding: const EdgeInsets.all(11),
          decoration: BoxDecoration(
            color: selected
                ? accent.withValues(alpha: .14)
                : const Color(0xFF24282E),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected ? accent : const Color(0xFF3A4048),
            ),
          ),
          child: Row(
            children: [
              CircleAvatar(
                backgroundColor: accent.withValues(alpha: .16),
                child: Icon(Icons.two_wheeler_rounded, color: accent),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.clientName.isEmpty
                          ? 'Cliente registrado'
                          : item.clientName,
                      style: const TextStyle(fontWeight: FontWeight.w900),
                    ),
                    Text(
                      '${motorcycle?.displayName ?? item.motorcycleName}  |  Placa: ${motorcycle?.plate.isNotEmpty == true ? motorcycle!.plate : 'Sin placa'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFFC4C8CE),
                        fontSize: 12,
                      ),
                    ),
                    Text(
                      'Falla: ${item.notes.isEmpty ? item.serviceType : item.notes}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFFD6DAE0),
                        fontSize: 12,
                      ),
                    ),
                    Text(
                      '${_agendaDate(item.date)} · ${item.time}',
                      style: TextStyle(
                        color: accent,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              _AgendaStatusChip(item: item),
            ],
          ),
        ),
      ),
    ),
  );
}

class _AgendaStatusChip extends StatelessWidget {
  const _AgendaStatusChip({required this.item});
  final ClientAppointment item;
  @override
  Widget build(BuildContext context) {
    final color = item.status == 'Solicitada'
        ? const Color(0xFFFFB020)
        : item.status == 'En proceso'
        ? const Color(0xFF46A6FF)
        : const Color(0xFF20C77A);
    final label = item.status == 'Solicitada'
        ? 'Solicitada'
        : item.status == 'En proceso'
        ? 'En proceso'
        : 'Aceptada';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .18),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 11,
          fontWeight: FontWeight.w900,
        ),
      ),
    );
  }
}

class _AgendaDetailLine extends StatelessWidget {
  const _AgendaDetailLine({
    required this.icon,
    required this.label,
    required this.value,
  });
  final IconData icon;
  final String label;
  final String value;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Row(
      children: [
        const SizedBox(width: 0),
        Icon(icon, size: 18, color: Color(0xFFB7BDC5)),
        const SizedBox(width: 8),
        Text('$label: ', style: const TextStyle(fontWeight: FontWeight.w800)),
        Expanded(child: Text(value, overflow: TextOverflow.ellipsis)),
      ],
    ),
  );
}

String _agendaDate(DateTime date) =>
    '${date.day.toString().padLeft(2, '0')}/${date.month.toString().padLeft(2, '0')}/${date.year}';

String _receptionWindow(String time) {
  final hour = int.tryParse(time.split(':').first) ?? 8;
  return hour < 12 ? 'Mañana · $time' : 'Tarde · $time';
}

int _moneyValue(String value) =>
    int.tryParse(value.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;

String _moneyInput(int value) {
  // Un campo sin valor no debe sugerir que el precio es cero: el
  // administrador escribe el precio real directamente en la tabla.
  if (value <= 0) return '';
  final raw = value.toString();
  final buffer = StringBuffer();
  for (var index = 0; index < raw.length; index++) {
    if (index > 0 && (raw.length - index) % 3 == 0) buffer.write('.');
    buffer.write(raw[index]);
  }
  return buffer.toString();
}

class _MoneyThousandsFormatter extends TextInputFormatter {
  const _MoneyThousandsFormatter();

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    final digits = newValue.text.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.isEmpty) return const TextEditingValue();
    final formatted = _moneyInput(int.tryParse(digits) ?? 0);
    return TextEditingValue(
      text: formatted,
      selection: TextSelection.collapsed(offset: formatted.length),
    );
  }
}

class _ServicePartDraft {
  _ServicePartDraft({
    String name = '',
    String brand = '',
    int quantity = 1,
    int price = 0,
  }) : name = TextEditingController(text: name),
       brand = TextEditingController(text: brand),
       quantity = TextEditingController(text: '$quantity'),
       price = TextEditingController(text: _moneyInput(price));
  final TextEditingController name;
  final TextEditingController brand;
  final TextEditingController quantity;
  final TextEditingController price;
  ClientServiceReportLine toLine() => ClientServiceReportLine(
    name: name.text.trim(),
    brand: brand.text.trim(),
    quantity: int.tryParse(quantity.text.trim()) ?? 1,
    unitPriceCents: _moneyValue(price.text) * 100,
  );
  void dispose() {
    name.dispose();
    brand.dispose();
    quantity.dispose();
    price.dispose();
  }
}

class _ServiceLaborDraft {
  _ServiceLaborDraft({String description = '', int price = 0})
    : description = TextEditingController(text: description),
      price = TextEditingController(text: _moneyInput(price));
  final TextEditingController description;
  final TextEditingController price;
  ClientServiceLaborLine toLine() {
    final amount = _moneyValue(price.text);
    return ClientServiceLaborLine(
      // Si el administrador registra solo el valor, el trabajo igualmente
      // debe cobrarse. Se conserva un nombre claro en la orden del cliente.
      description: description.text.trim().isEmpty && amount > 0
          ? 'Mano de obra'
          : description.text.trim(),
      priceCents: amount * 100,
    );
  }

  void dispose() {
    description.dispose();
    price.dispose();
  }
}

class _ServiceUpdateDraft {
  _ServiceUpdateDraft({
    String message = '',
    DateTime? createdAt,
    List<String> photosBase64 = const [],
  }) : message = TextEditingController(text: message),
       createdAt = createdAt ?? DateTime.now() {
    for (final encoded in photosBase64) {
      try {
        photos.add(base64Decode(encoded));
      } catch (_) {
        // Una evidencia inválida no debe impedir editar el resto de la orden.
      }
    }
  }

  final TextEditingController message;
  final DateTime createdAt;
  final List<Uint8List> photos = [];

  ClientServiceUpdate? toUpdate() {
    final text = message.text.trim();
    if (text.isEmpty) return null;
    return ClientServiceUpdate(
      message: text,
      createdAt: createdAt,
      photosBase64: photos.map(base64Encode).toList(),
    );
  }

  void dispose() => message.dispose();
}

/// Miniatura reutilizable en el formulario responsivo de la orden. Mantiene la
/// evidencia visible sin reducir el ancho disponible para los botones en móvil.
class _ServicePhotoTile extends StatelessWidget {
  const _ServicePhotoTile({required this.photo, required this.onDelete});

  final Uint8List photo;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Image.memory(photo, width: 112, height: 86, fit: BoxFit.cover),
      ),
      Positioned(
        top: 2,
        right: 2,
        child: CircleAvatar(
          radius: 14,
          backgroundColor: const Color(0xFFE53935),
          child: IconButton(
            padding: EdgeInsets.zero,
            iconSize: 16,
            color: Colors.white,
            tooltip: 'Eliminar foto',
            onPressed: onDelete,
            icon: const Icon(Icons.delete_outline),
          ),
        ),
      ),
    ],
  );
}

class _WorkshopServicePanel extends StatefulWidget {
  const _WorkshopServicePanel({required this.workshopId, required this.brand});

  final String workshopId;
  final WorkshopBrand brand;

  @override
  State<_WorkshopServicePanel> createState() => _WorkshopServicePanelState();
}

class _WorkshopServicePanelState extends State<_WorkshopServicePanel> {
  final _store = ClientServiceStore();
  List<ClientAppointment> _appointments = const [];
  List<ClientAppointment> _deliveredAppointments = const [];
  List<WorkshopMechanic> _mechanics = const [];
  String? _selectedServiceId;
  final _serviceSearch = TextEditingController();
  String _serviceStageFilter = 'Todas';
  RealtimeChannel? _appointmentsChannel;

  @override
  void initState() {
    super.initState();
    _serviceSearch.addListener(() => setState(() {}));
    ClientServiceStore.revision.addListener(_load);
    _load();
    _listenForAppointmentChanges();
  }

  @override
  void dispose() {
    _serviceSearch.dispose();
    ClientServiceStore.revision.removeListener(_load);
    if (_appointmentsChannel != null) {
      ApiClient().client.removeChannel(_appointmentsChannel!);
    }
    super.dispose();
  }

  void _listenForAppointmentChanges() {
    if (!ApiClient.cloudEnabled || widget.workshopId.isEmpty) return;
    _appointmentsChannel = ApiClient().client
        .channel('service-appointments-${widget.workshopId}')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'appointments',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'workshop_id',
            value: widget.workshopId,
          ),
          callback: (_) {
            if (mounted) _load();
          },
        )
        .subscribe();
  }

  List<ClientAppointment> get _filteredServiceAppointments {
    final query = _serviceSearch.text.trim().toLowerCase();
    return _appointments.where((item) {
      final matchesStage =
          _serviceStageFilter == 'Todas' ||
          item.serviceStage == _serviceStageFilter;
      final source =
          '${item.clientName} ${item.clientPhone} ${item.motorcycleName} ${item.serviceType} ${item.notes} ${item.mechanicName}'
              .toLowerCase();
      return matchesStage && (query.isEmpty || source.contains(query));
    }).toList();
  }

  int _daysInWorkshop(ClientAppointment item) {
    final start = DateTime(item.date.year, item.date.month, item.date.day);
    return DateTime.now().difference(start).inDays.clamp(0, 9999);
  }

  Future<void> _load() async {
    final results = await Future.wait([
      _store.listWorkshopAppointments(widget.workshopId),
      WorkshopMechanicStore().list(widget.workshopId, includeInactive: true),
    ]);
    if (!mounted) return;
    setState(() {
      final allAppointments = results[0] as List<ClientAppointment>;
      // Una moto entregada pertenece al historial del cliente, no a la
      // agenda operativa. Así no puede volver a aceptarse ni asignarse.
      _appointments = allAppointments
          .where((item) => item.isOpen)
          .toList(growable: false);
      _deliveredAppointments =
          allAppointments
              .where((item) => item.serviceStage == 'Entregada')
              .toList()
            ..sort((a, b) => b.startsAt.compareTo(a.startsAt));
      _mechanics = results[1] as List<WorkshopMechanic>;
      _selectedServiceId ??= _appointments.isEmpty
          ? null
          : _appointments.first.id;
      if (!_appointments.any((item) => item.id == _selectedServiceId)) {
        _selectedServiceId = _appointments.isEmpty
            ? null
            : _appointments.first.id;
      }
    });
  }

  Future<void> _addServiceNote(ClientAppointment appointment) async {
    final controller = TextEditingController();
    final note = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Registrar novedad del servicio'),
        content: TextField(
          controller: controller,
          minLines: 3,
          maxLines: 6,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Daño adicional, hallazgo o novedad',
            hintText: 'Ej. Se encontró desgaste adicional en la cadena.',
            alignLabelWithHint: true,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancelar'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(context, controller.text),
            icon: const Icon(Icons.note_add_outlined),
            label: const Text('Guardar novedad'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (note == null || note.trim().isEmpty) return;
    try {
      await _store.addAppointmentNote(appointment, note);
      await _load();
    } on AppointmentPersistenceException {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No se pudo guardar la novedad.')),
      );
    }
  }

  Future<bool> _legacyEditServiceReport(ClientAppointment appointment) async {
    final report = appointment.serviceReport;
    final mileage = TextEditingController(text: report.mileage);
    final mechanic = TextEditingController(
      text: report.mechanicName.isNotEmpty
          ? report.mechanicName
          : appointment.mechanicName,
    );
    final diagnosis = TextEditingController(text: report.diagnosis);
    final parts = TextEditingController(
      text: report.parts
          .map(
            (item) =>
                '${item.name} | ${item.brand} | ${item.quantity} | ${item.unitPriceCents ~/ 100}',
          )
          .join('\n'),
    );
    final labor = TextEditingController(
      text: report.labor
          .map((item) => '${item.description} | ${item.priceCents ~/ 100}')
          .join('\n'),
    );
    final shouldPublish = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            Icon(Icons.receipt_long_rounded, color: widget.brand.accentColor),
            const SizedBox(width: 10),
            const Expanded(child: Text('Orden detallada del servicio')),
          ],
        ),
        content: SizedBox(
          width: 720,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: widget.brand.accentColor.withValues(alpha: .12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    'Orden ${appointment.id.isEmpty ? 'sin número' : appointment.id.substring(0, appointment.id.length < 8 ? appointment.id.length : 8).toUpperCase()} · '
                    '${appointment.motorcycleName}\nEl cliente verá estos datos en tiempo real y podrá descargar la factura.',
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Información del servicio',
                  style: TextStyle(fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: mileage,
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.speed_outlined),
                    labelText: 'Kilometraje de ingreso',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: mechanic,
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.engineering_outlined),
                    labelText: 'Mecánico que atendió *',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: diagnosis,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.description_outlined),
                    labelText: 'Diagnóstico, daños o novedades *',
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: 10),
                const Text(
                  'Repuestos instalados',
                  style: TextStyle(fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 4),
                const Text(
                  'Una línea por repuesto: nombre | marca | cantidad | precio unitario',
                  style: TextStyle(color: Color(0xFFAAB0B8), fontSize: 11),
                ),
                const SizedBox(height: 7),
                TextField(
                  controller: parts,
                  minLines: 3,
                  maxLines: 7,
                  decoration: const InputDecoration(
                    labelText: 'Repuestos instalados',
                    hintText:
                        'Nombre | Marca | Cantidad | Precio\nEj. Aceite de motor | Motul | 1 | 45000',
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: 10),
                const Text(
                  'Mano de obra',
                  style: TextStyle(fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 4),
                const Text(
                  'Una línea por trabajo: descripción | precio',
                  style: TextStyle(color: Color(0xFFAAB0B8), fontSize: 11),
                ),
                const SizedBox(height: 7),
                TextField(
                  controller: labor,
                  minLines: 2,
                  maxLines: 6,
                  decoration: const InputDecoration(
                    labelText: 'Mano de obra',
                    hintText:
                        'Trabajo realizado | Precio\nEj. Cambio de aceite | 20000',
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: 16),
                AnimatedBuilder(
                  animation: Listenable.merge([parts, labor]),
                  builder: (context, _) => _liveReportTable(
                    _reportParts(parts.text),
                    _reportLabor(labor.text),
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancelar'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.publish_outlined),
            label: const Text('Publicar para el cliente'),
          ),
        ],
      ),
    );
    if (shouldPublish == true) {
      if (mechanic.text.trim().isEmpty || diagnosis.text.trim().isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Completa el mecánico y el diagnóstico antes de publicar la orden.',
              ),
            ),
          );
        }
        mileage.dispose();
        mechanic.dispose();
        diagnosis.dispose();
        parts.dispose();
        labor.dispose();
        return false;
      }
      try {
        final updated = ClientServiceReport(
          published: true,
          mileage: mileage.text.trim(),
          mechanicName: mechanic.text.trim(),
          diagnosis: diagnosis.text.trim(),
          parts: _reportParts(parts.text),
          labor: _reportLabor(labor.text),
        );
        await _store.saveServiceReport(appointment, updated);
        await _load();
        mileage.dispose();
        mechanic.dispose();
        diagnosis.dispose();
        parts.dispose();
        labor.dispose();
        return true;
      } on AppointmentPersistenceException {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'No se pudo publicar la orden. Inténtalo de nuevo.',
              ),
            ),
          );
        }
      }
    }
    mileage.dispose();
    mechanic.dispose();
    diagnosis.dispose();
    parts.dispose();
    labor.dispose();
    return false;
  }

  Future<bool> _editServiceReport(ClientAppointment appointment) async {
    final report = appointment.serviceReport;
    final mechanic = TextEditingController(
      text: report.mechanicName.isNotEmpty
          ? report.mechanicName
          : appointment.mechanicName,
    );
    final mileage = TextEditingController(text: report.mileage);
    final diagnosis = TextEditingController(text: report.diagnosis);
    final partRows = report.parts
        .map(
          (item) => _ServicePartDraft(
            name: item.name,
            brand: item.brand,
            quantity: item.quantity,
            price: item.unitPriceCents ~/ 100,
          ),
        )
        .toList();
    final laborRows = report.labor
        .map(
          (item) => _ServiceLaborDraft(
            description: item.description,
            price: item.priceCents ~/ 100,
          ),
        )
        .toList();
    final updateRows = report.updates
        .map(
          (item) => _ServiceUpdateDraft(
            message: item.message,
            createdAt: item.createdAt,
            photosBase64: item.photosBase64,
          ),
        )
        .toList();
    if (partRows.isEmpty) partRows.add(_ServicePartDraft());
    if (laborRows.isEmpty) laborRows.add(_ServiceLaborDraft());
    final photos = <Uint8List>[];
    for (final value in report.photosBase64) {
      try {
        photos.add(base64Decode(value));
      } catch (_) {}
    }
    final saved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          // Esta orden también se completa desde teléfonos. El diseño de
          // escritorio usa tablas y filas horizontales; en una pantalla
          // angosta cada una pasa a ser una tarjeta legible y táctil.
          // Hasta 900 px usamos la composición vertical: cubre teléfonos y
          // tabletas en vertical sin encoger columnas ni botones táctiles.
          final isCompact = MediaQuery.sizeOf(context).width < 900;
          final cleanParts = partRows
              .map((row) => row.toLine())
              .where((row) => row.name.isNotEmpty)
              .toList();
          final cleanLabor = laborRows
              .map((row) => row.toLine())
              .where((row) => row.description.isNotEmpty || row.priceCents > 0)
              .toList();
          final partsTotal = cleanParts.fold<int>(
            0,
            (sum, row) => sum + row.subtotalCents,
          );
          final laborTotal = cleanLabor.fold<int>(
            0,
            (sum, row) => sum + row.priceCents,
          );
          final total = partsTotal + laborTotal;
          Widget tableField(
            TextEditingController controller, {
            TextInputType keyboard = TextInputType.text,
            TextAlign align = TextAlign.left,
            bool money = false,
            String? hint,
          }) => TextField(
            controller: controller,
            keyboardType: keyboard,
            textAlign: align,
            inputFormatters: money ? const [_MoneyThousandsFormatter()] : null,
            style: const TextStyle(
              color: Colors.black,
              fontWeight: FontWeight.w600,
            ),
            cursorColor: const Color(0xFF124F91),
            onChanged: (_) => setDialogState(() {}),
            decoration: const InputDecoration(
              isDense: true,
              border: InputBorder.none,
              contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 8),
              hintStyle: TextStyle(
                color: Color(0xFF52606D),
                fontWeight: FontWeight.w600,
              ),
            ).copyWith(hintText: hint),
          );
          Future<void> addPhotos(ImageSource? source) async {
            if (source != null) {
              // En móvil abre la cámara nativa. No reducimos la calidad ni
              // imponemos un máximo de dimensiones a la evidencia tomada.
              final picked = await ImagePicker().pickImage(source: source);
              if (picked != null) photos.add(await picked.readAsBytes());
            } else {
              final picked = await FilePicker.platform.pickFiles(
                type: FileType.image,
                allowMultiple: true,
                withData: true,
              );
              for (final file in picked?.files ?? const <PlatformFile>[]) {
                if (file.bytes != null) photos.add(file.bytes!);
              }
            }
            setDialogState(() {});
          }

          Future<void> addUpdatePhotos(
            _ServiceUpdateDraft update,
            ImageSource? source,
          ) async {
            if (source != null) {
              final picked = await ImagePicker().pickImage(source: source);
              if (picked != null) update.photos.add(await picked.readAsBytes());
            } else {
              final picked = await FilePicker.platform.pickFiles(
                type: FileType.image,
                allowMultiple: true,
                withData: true,
              );
              for (final file in picked?.files ?? const <PlatformFile>[]) {
                if (file.bytes != null) update.photos.add(file.bytes!);
              }
            }
            setDialogState(() {});
          }

          return Dialog(
            backgroundColor: const Color(0xFF0C2445),
            insetPadding: EdgeInsets.symmetric(
              horizontal: isCompact ? 12 : 28,
              vertical: isCompact ? 8 : 18,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 1240,
                maxHeight: isCompact
                    ? MediaQuery.sizeOf(context).height * .94
                    : 830,
              ),
              child: SingleChildScrollView(
                padding: EdgeInsets.all(isCompact ? 16 : 24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.two_wheeler_rounded,
                          size: isCompact ? 31 : 46,
                          color: Colors.white,
                        ),
                        SizedBox(width: isCompact ? 9 : 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Orden detallada del servicio',
                                style: TextStyle(
                                  fontSize: isCompact ? 22 : 29,
                                  fontWeight: FontWeight.w900,
                                ),
                              ),
                              SizedBox(height: 3),
                              Text(
                                'El cliente verá esta información en tiempo real y podrá descargar la factura.',
                                style: TextStyle(
                                  color: Color(0xFFD2E0F5),
                                  fontSize: isCompact ? 12 : 14,
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          tooltip: 'Cerrar sin publicar',
                          onPressed: () => Navigator.pop(dialogContext, false),
                          icon: const Icon(Icons.close_rounded),
                        ),
                        if (!isCompact)
                          Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFF1976D2),
                            borderRadius: BorderRadius.circular(25),
                            border: Border.all(color: Colors.white54),
                          ),
                          child: Text(
                            'Orden N.º ${appointment.id.isEmpty ? 'NUEVA' : appointment.id.substring(0, appointment.id.length < 8 ? appointment.id.length : 8).toUpperCase()}',
                            style: const TextStyle(fontWeight: FontWeight.w900),
                          ),
                          ),
                      ],
                    ),
                    if (isCompact) ...[
                      const SizedBox(height: 10),
                      Align(
                        alignment: Alignment.centerRight,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFF1976D2),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(color: Colors.white54),
                          ),
                          child: Text(
                            'Orden N.º ${appointment.id.isEmpty ? 'NUEVA' : appointment.id.substring(0, appointment.id.length < 8 ? appointment.id.length : 8).toUpperCase()}',
                            style: const TextStyle(fontWeight: FontWeight.w900),
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 18),
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: const Color(0xFF0B1C34),
                        borderRadius: BorderRadius.circular(13),
                        border: Border.all(color: const Color(0xFF7CC0FF)),
                      ),
                      child: Column(
                        children: [
                          isCompact
                              ? Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Text(
                                      'Mecánico que atendió',
                                      style: TextStyle(
                                        fontSize: 17,
                                        fontWeight: FontWeight.w900,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                    TextField(
                                      controller: mechanic,
                                      decoration: const InputDecoration(
                                        prefixIcon: Icon(Icons.engineering_outlined),
                                        hintText: 'Nombre del mecánico',
                                      ),
                                    ),
                                  ],
                                )
                              : Row(
                            children: [
                              const Expanded(
                                child: Text(
                                  'Mecánico que atendió',
                                  style: TextStyle(
                                    fontSize: 17,
                                    fontWeight: FontWeight.w900,
                                  ),
                                ),
                              ),
                              Expanded(
                                flex: 2,
                                child: TextField(
                                  controller: mechanic,
                                  decoration: const InputDecoration(
                                    prefixIcon: Icon(
                                      Icons.engineering_outlined,
                                    ),
                                    hintText: 'Nombre del mecánico',
                                  ),
                                ),
                              ),
                            ],
                          ),
                          SizedBox(height: isCompact ? 12 : 10),
                          isCompact
                              ? Column(
                                  children: [
                                    TextField(
                                      controller: mileage,
                                      keyboardType: TextInputType.number,
                                      decoration: const InputDecoration(
                                        prefixIcon: Icon(Icons.speed_outlined),
                                        labelText: 'Kilometraje de ingreso',
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    TextField(
                                      controller: diagnosis,
                                      minLines: 3,
                                      maxLines: 5,
                                      decoration: const InputDecoration(
                                        prefixIcon: Icon(Icons.description_outlined),
                                        labelText: 'Diagnóstico, daños o novedades',
                                        alignLabelWithHint: true,
                                      ),
                                    ),
                                  ],
                                )
                              : Row(
                            children: [
                              Expanded(
                                child: TextField(
                                  controller: mileage,
                                  keyboardType: TextInputType.number,
                                  decoration: const InputDecoration(
                                    prefixIcon: Icon(Icons.speed_outlined),
                                    labelText: 'Kilometraje de ingreso',
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                flex: 2,
                                child: TextField(
                                  controller: diagnosis,
                                  minLines: 1,
                                  maxLines: 3,
                                  decoration: const InputDecoration(
                                    prefixIcon: Icon(
                                      Icons.description_outlined,
                                    ),
                                    labelText: 'Diagnóstico, daños o novedades',
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Container(
                      padding: const EdgeInsets.all(15),
                      decoration: BoxDecoration(
                        color: const Color(0xFF103B6A),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFF6DB6FF)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          isCompact
                              ? Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Row(
                                      children: [
                                        Icon(Icons.timeline_rounded),
                                        SizedBox(width: 9),
                                        Expanded(
                                          child: Text(
                                            'Novedades y avances del servicio',
                                            style: TextStyle(
                                              fontSize: 18,
                                              fontWeight: FontWeight.w900,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 5),
                                    Align(
                                      alignment: Alignment.centerLeft,
                                      child: TextButton.icon(
                                        onPressed: () => setDialogState(
                                          () => updateRows.add(_ServiceUpdateDraft()),
                                        ),
                                        icon: const Icon(Icons.add_circle_outline),
                                        label: const Text('Agregar novedad'),
                                      ),
                                    ),
                                  ],
                                )
                              : Row(
                            children: [
                              const Icon(Icons.timeline_rounded),
                              const SizedBox(width: 9),
                              const Expanded(
                                child: Text(
                                  'Novedades y avances del servicio',
                                  style: TextStyle(
                                    fontSize: 18,
                                    fontWeight: FontWeight.w900,
                                  ),
                                ),
                              ),
                              TextButton.icon(
                                onPressed: () => setDialogState(
                                  () => updateRows.add(_ServiceUpdateDraft()),
                                ),
                                icon: const Icon(Icons.add_circle_outline),
                                label: const Text('Agregar novedad'),
                              ),
                            ],
                          ),
                          const SizedBox(height: 3),
                          const Text(
                            'El cliente verá cada avance al publicar la orden. Puedes adjuntar fotos a cada novedad.',
                            style: TextStyle(
                              color: Color(0xFFD7E8FA),
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 10),
                          if (updateRows.isEmpty)
                            const Padding(
                              padding: EdgeInsets.symmetric(vertical: 8),
                              child: Text(
                                'Aún no hay novedades registradas.',
                                style: TextStyle(color: Color(0xFFD7E8FA)),
                              ),
                            ),
                          for (
                            var index = 0;
                            index < updateRows.length;
                            index++
                          )
                            Container(
                              margin: const EdgeInsets.only(bottom: 10),
                              padding: const EdgeInsets.all(11),
                              decoration: BoxDecoration(
                                color: const Color(0xFF0B2446),
                                borderRadius: BorderRadius.circular(9),
                                border: Border.all(
                                  color: const Color(0xFF77B9F5),
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      const Icon(
                                        Icons.update_rounded,
                                        color: Color(0xFF73C3FF),
                                      ),
                                      const SizedBox(width: 7),
                                      Expanded(
                                        child: Text(
                                          '${updateRows[index].createdAt.day.toString().padLeft(2, '0')}/${updateRows[index].createdAt.month.toString().padLeft(2, '0')}/${updateRows[index].createdAt.year} · ${updateRows[index].createdAt.hour.toString().padLeft(2, '0')}:${updateRows[index].createdAt.minute.toString().padLeft(2, '0')}',
                                          style: const TextStyle(
                                            color: Color(0xFFD7E8FA),
                                            fontSize: 12,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                      ),
                                      IconButton(
                                        tooltip: 'Eliminar novedad',
                                        onPressed: () => setDialogState(() {
                                          updateRows[index].dispose();
                                          updateRows.removeAt(index);
                                        }),
                                        icon: const Icon(
                                          Icons.delete_outline,
                                          color: Color(0xFFFF7777),
                                        ),
                                      ),
                                    ],
                                  ),
                                  TextField(
                                    controller: updateRows[index].message,
                                    minLines: 2,
                                    maxLines: 4,
                                    onChanged: (_) => setDialogState(() {}),
                                    decoration: const InputDecoration(
                                      hintText:
                                          'Ej. Se encontró desgaste adicional en la cadena.',
                                      labelText:
                                          'Novedad o avance para el cliente',
                                      alignLabelWithHint: true,
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      for (
                                        var photoIndex = 0;
                                        photoIndex <
                                            updateRows[index].photos.length;
                                        photoIndex++
                                      )
                                        Stack(
                                          children: [
                                            ClipRRect(
                                              borderRadius:
                                                  BorderRadius.circular(6),
                                              child: Image.memory(
                                                updateRows[index]
                                                    .photos[photoIndex],
                                                width: 68,
                                                height: 54,
                                                fit: BoxFit.cover,
                                              ),
                                            ),
                                            Positioned(
                                              top: -5,
                                              right: -5,
                                              child: IconButton(
                                                visualDensity:
                                                    VisualDensity.compact,
                                                onPressed: () => setDialogState(
                                                  () => updateRows[index].photos
                                                      .removeAt(photoIndex),
                                                ),
                                                icon: const Icon(
                                                  Icons.cancel,
                                                  color: Color(0xFFFF7777),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      OutlinedButton.icon(
                                        onPressed: () => addUpdatePhotos(
                                          updateRows[index],
                                          ImageSource.camera,
                                        ),
                                        icon: const Icon(
                                          Icons.camera_alt_outlined,
                                        ),
                                        label: const Text('Tomar foto'),
                                      ),
                                      OutlinedButton.icon(
                                        onPressed: () => addUpdatePhotos(
                                          updateRows[index],
                                          null,
                                        ),
                                        icon: const Icon(
                                          Icons.add_photo_alternate_outlined,
                                        ),
                                        label: const Text('Subir fotos'),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Container(
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFF74B7F6)),
                      ),
                      child: Column(
                        children: [
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(13),
                            decoration: const BoxDecoration(
                              color: Color(0xFF145AA2),
                              borderRadius: BorderRadius.vertical(
                                top: Radius.circular(11),
                              ),
                            ),
                            child: const Text(
                              '⚙  Repuesto(s) cambiado(s)',
                              style: TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.w900,
                              ),
                            ),
                          ),
                          if (!isCompact)
                            Table(
                            columnWidths: const {
                              0: FlexColumnWidth(3),
                              1: FlexColumnWidth(1.3),
                              2: FlexColumnWidth(1),
                              3: FlexColumnWidth(1.5),
                              4: FlexColumnWidth(1.5),
                              5: FixedColumnWidth(46),
                            },
                            border: TableBorder.all(
                              color: const Color(0xFF8EA3B9),
                            ),
                            children: [
                              TableRow(
                                decoration: const BoxDecoration(
                                  color: Color(0xFF2373BE),
                                ),
                                children: const [
                                  Padding(
                                    padding: EdgeInsets.all(9),
                                    child: Text(
                                      'Repuesto',
                                      style: TextStyle(
                                        fontWeight: FontWeight.w900,
                                      ),
                                    ),
                                  ),
                                  Padding(
                                    padding: EdgeInsets.all(9),
                                    child: Text(
                                      'Marca',
                                      style: TextStyle(
                                        fontWeight: FontWeight.w900,
                                      ),
                                    ),
                                  ),
                                  Padding(
                                    padding: EdgeInsets.all(9),
                                    child: Text(
                                      'Cantidad',
                                      style: TextStyle(
                                        fontWeight: FontWeight.w900,
                                      ),
                                    ),
                                  ),
                                  Padding(
                                    padding: EdgeInsets.all(9),
                                    child: Text(
                                      'Valor unitario',
                                      style: TextStyle(
                                        fontWeight: FontWeight.w900,
                                      ),
                                    ),
                                  ),
                                  Padding(
                                    padding: EdgeInsets.all(9),
                                    child: Text(
                                      'Subtotal',
                                      style: TextStyle(
                                        fontWeight: FontWeight.w900,
                                      ),
                                    ),
                                  ),
                                  SizedBox(),
                                ],
                              ),
                              for (final row in partRows)
                                TableRow(
                                  children: [
                                    tableField(row.name),
                                    tableField(row.brand),
                                    tableField(
                                      row.quantity,
                                      keyboard: TextInputType.number,
                                      align: TextAlign.center,
                                    ),
                                    tableField(
                                      row.price,
                                      keyboard: TextInputType.number,
                                      align: TextAlign.right,
                                      money: true,
                                    ),
                                    Padding(
                                      padding: const EdgeInsets.all(9),
                                      child: Text(
                                        commerceMoney(
                                          row.toLine().subtotalCents,
                                        ),
                                        textAlign: TextAlign.right,
                                        style: const TextStyle(
                                          color: Colors.black,
                                          fontWeight: FontWeight.w900,
                                        ),
                                      ),
                                    ),
                                    IconButton(
                                      onPressed: partRows.length == 1
                                          ? null
                                          : () => setDialogState(() {
                                              row.dispose();
                                              partRows.remove(row);
                                            }),
                                      icon: const Icon(
                                        Icons.delete_outline,
                                        color: Color(0xFFE53935),
                                      ),
                                    ),
                                  ],
                                ),
                            ],
                          ),
                          if (isCompact)
                            Padding(
                              padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                              child: Column(
                                children: [
                                  for (final row in partRows)
                                    Container(
                                      width: double.infinity,
                                      margin: const EdgeInsets.only(bottom: 10),
                                      padding: const EdgeInsets.all(12),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFFF6F9FD),
                                        borderRadius: BorderRadius.circular(10),
                                        border: Border.all(color: const Color(0xFFB7C9DA)),
                                      ),
                                      child: Column(
                                        children: [
                                          tableField(row.name, hint: 'Repuesto'),
                                          const Divider(height: 18),
                                          tableField(row.brand, hint: 'Marca'),
                                          const SizedBox(height: 10),
                                          Row(
                                            children: [
                                              Expanded(child: tableField(row.quantity, keyboard: TextInputType.number, align: TextAlign.center, hint: 'Cant.')),
                                              const SizedBox(width: 10),
                                              Expanded(flex: 2, child: tableField(row.price, keyboard: TextInputType.number, align: TextAlign.right, money: true, hint: 'Valor unitario')),
                                            ],
                                          ),
                                          const SizedBox(height: 8),
                                          Row(
                                            children: [
                                              Expanded(
                                                child: Text(
                                                  'Subtotal: ${commerceMoney(row.toLine().subtotalCents)}',
                                                  textAlign: TextAlign.right,
                                                  style: const TextStyle(color: Colors.black, fontWeight: FontWeight.w900),
                                                ),
                                              ),
                                              IconButton(
                                                tooltip: 'Eliminar repuesto',
                                                onPressed: partRows.length == 1 ? null : () => setDialogState(() {
                                                  row.dispose();
                                                  partRows.remove(row);
                                                }),
                                                icon: const Icon(Icons.delete_outline, color: Color(0xFFE53935)),
                                              ),
                                            ],
                                          ),
                                        ],
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              onPressed: () => setDialogState(
                                () => partRows.add(_ServicePartDraft()),
                              ),
                              icon: const Icon(Icons.add_circle_outline),
                              label: const Text('Agregar repuesto'),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Container(
                      padding: const EdgeInsets.all(15),
                      decoration: BoxDecoration(
                        color: const Color(0xFF103B6A),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFF6DB6FF)),
                      ),
                      child: isCompact
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  '📷  Fotos del servicio',
                                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900),
                                ),
                                const SizedBox(height: 7),
                                const Text(
                                  'Toma o sube evidencias del trabajo realizado. Serán visibles para el cliente.',
                                  style: TextStyle(color: Color(0xFFD7E8FA)),
                                ),
                                const SizedBox(height: 12),
                                Wrap(
                                  spacing: 10,
                                  runSpacing: 10,
                                  children: [
                                    for (var index = 0; index < photos.length; index++) _ServicePhotoTile(
                                      photo: photos[index],
                                      onDelete: () => setDialogState(() => photos.removeAt(index)),
                                    ),
                                    OutlinedButton.icon(
                                      onPressed: () => addPhotos(ImageSource.camera),
                                      icon: const Icon(Icons.camera_alt_outlined),
                                      label: const Text('Tomar foto'),
                                    ),
                                    OutlinedButton.icon(
                                      onPressed: () => addPhotos(null),
                                      icon: const Icon(Icons.upload_file_outlined),
                                      label: const Text('Subir imágenes'),
                                    ),
                                  ],
                                ),
                              ],
                            )
                          : Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Expanded(
                            flex: 2,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '📷  Fotos del servicio',
                                  style: TextStyle(
                                    fontSize: 18,
                                    fontWeight: FontWeight.w900,
                                  ),
                                ),
                                SizedBox(height: 7),
                                Text(
                                  'Toma o sube evidencias del trabajo realizado. Serán visibles para el cliente.',
                                  style: TextStyle(color: Color(0xFFD7E8FA)),
                                ),
                              ],
                            ),
                          ),
                          Expanded(
                            flex: 4,
                            child: Wrap(
                              spacing: 10,
                              runSpacing: 10,
                              children: [
                                for (
                                  var index = 0;
                                  index < photos.length;
                                  index++
                                )
                                  Stack(
                                    children: [
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(8),
                                        child: Image.memory(
                                          photos[index],
                                          width: 112,
                                          height: 86,
                                          fit: BoxFit.cover,
                                        ),
                                      ),
                                      Positioned(
                                        top: 2,
                                        right: 2,
                                        child: CircleAvatar(
                                          radius: 14,
                                          backgroundColor: const Color(
                                            0xFFE53935,
                                          ),
                                          child: IconButton(
                                            padding: EdgeInsets.zero,
                                            iconSize: 16,
                                            color: Colors.white,
                                            onPressed: () => setDialogState(
                                              () => photos.removeAt(index),
                                            ),
                                            icon: const Icon(
                                              Icons.delete_outline,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                OutlinedButton.icon(
                                  onPressed: () =>
                                      addPhotos(ImageSource.camera),
                                  icon: const Icon(Icons.camera_alt_outlined),
                                  label: const Text('Tomar foto'),
                                ),
                                OutlinedButton.icon(
                                  onPressed: () => addPhotos(null),
                                  icon: const Icon(Icons.upload_file_outlined),
                                  label: const Text('Subir imágenes'),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Container(
                      decoration: BoxDecoration(
                        color: const Color(0xFF102B50),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFF75B6F4)),
                      ),
                      child: Column(
                        children: [
                          Padding(
                            padding: const EdgeInsets.all(13),
                            child: isCompact
                                ? Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      const Row(
                                        children: [
                                          Icon(Icons.handyman_outlined),
                                          SizedBox(width: 9),
                                          Text('Mano de obra', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900)),
                                        ],
                                      ),
                                      const SizedBox(height: 5),
                                      TextButton.icon(
                                        onPressed: () => setDialogState(() => laborRows.add(_ServiceLaborDraft())),
                                        icon: const Icon(Icons.add),
                                        label: const Text('Agregar trabajo'),
                                      ),
                                    ],
                                  )
                                : Row(
                              children: [
                                const Icon(Icons.handyman_outlined),
                                const SizedBox(width: 9),
                                const Expanded(
                                  child: Text(
                                    'Mano de obra',
                                    style: TextStyle(
                                      fontSize: 18,
                                      fontWeight: FontWeight.w900,
                                    ),
                                  ),
                                ),
                                TextButton.icon(
                                  onPressed: () => setDialogState(
                                    () => laborRows.add(_ServiceLaborDraft()),
                                  ),
                                  icon: const Icon(Icons.add),
                                  label: const Text('Agregar trabajo'),
                                ),
                              ],
                            ),
                          ),
                          for (final row in laborRows)
                            Padding(
                              padding: const EdgeInsets.fromLTRB(13, 0, 13, 8),
                              child: isCompact
                                  ? Column(
                                      children: [
                                        TextField(
                                          controller: row.description,
                                          onChanged: (_) => setDialogState(() {}),
                                          decoration: const InputDecoration(hintText: 'Trabajo realizado'),
                                        ),
                                        const SizedBox(height: 10),
                                        Row(
                                          children: [
                                            Expanded(
                                              child: TextField(
                                                controller: row.price,
                                                keyboardType: TextInputType.number,
                                                textAlign: TextAlign.right,
                                                inputFormatters: const [_MoneyThousandsFormatter()],
                                                onChanged: (_) => setDialogState(() {}),
                                                decoration: const InputDecoration(prefixText: '\$ ', hintText: 'Valor'),
                                              ),
                                            ),
                                            IconButton(
                                              onPressed: laborRows.length == 1 ? null : () => setDialogState(() {
                                                row.dispose();
                                                laborRows.remove(row);
                                              }),
                                              icon: const Icon(Icons.delete_outline, color: Color(0xFFE53935)),
                                            ),
                                          ],
                                        ),
                                      ],
                                    )
                                  : Row(
                                children: [
                                  Expanded(
                                    child: TextField(
                                      controller: row.description,
                                      onChanged: (_) => setDialogState(() {}),
                                      decoration: const InputDecoration(
                                        hintText: 'Trabajo realizado',
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  SizedBox(
                                    width: 160,
                                    child: TextField(
                                      controller: row.price,
                                      keyboardType: TextInputType.number,
                                      textAlign: TextAlign.right,
                                      inputFormatters: const [
                                        _MoneyThousandsFormatter(),
                                      ],
                                      onChanged: (_) => setDialogState(() {}),
                                      decoration: const InputDecoration(
                                        prefixText: '\$ ',
                                        hintText: 'Valor',
                                      ),
                                    ),
                                  ),
                                  IconButton(
                                    onPressed: laborRows.length == 1
                                        ? null
                                        : () => setDialogState(() {
                                            row.dispose();
                                            laborRows.remove(row);
                                          }),
                                    icon: const Icon(
                                      Icons.delete_outline,
                                      color: Color(0xFFE53935),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(17),
                      decoration: BoxDecoration(
                        color: const Color(0xFF0B2446),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFF75B6F4)),
                      ),
                      child: isCompact
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Row(
                                  children: [
                                    Icon(Icons.paid_rounded, color: Color(0xFFFFD24B), size: 30),
                                    SizedBox(width: 11),
                                    Text('Valor total a pagar', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900)),
                                  ],
                                ),
                                const SizedBox(height: 12),
                                Text('Repuestos ${commerceMoney(partsTotal)} · Mano de obra ${commerceMoney(laborTotal)}', style: const TextStyle(color: Color(0xFFC8DCF4), fontSize: 11)),
                                const SizedBox(height: 6),
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
                                    decoration: BoxDecoration(color: const Color(0xFF14BA56), borderRadius: BorderRadius.circular(9)),
                                    child: Text(commerceMoney(total), style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w900)),
                                  ),
                                ),
                              ],
                            )
                          : Row(
                        children: [
                          const Icon(
                            Icons.paid_rounded,
                            color: Color(0xFFFFD24B),
                            size: 30,
                          ),
                          const SizedBox(width: 11),
                          const Expanded(
                            child: Text(
                              'Valor total a pagar',
                              style: TextStyle(
                                fontSize: 22,
                                fontWeight: FontWeight.w900,
                              ),
                            ),
                          ),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Text(
                                'Repuestos ${commerceMoney(partsTotal)} · Mano de obra ${commerceMoney(laborTotal)}',
                                style: const TextStyle(
                                  color: Color(0xFFC8DCF4),
                                  fontSize: 11,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 18,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF14BA56),
                                  borderRadius: BorderRadius.circular(9),
                                ),
                                child: Text(
                                  commerceMoney(total),
                                  style: const TextStyle(
                                    fontSize: 24,
                                    fontWeight: FontWeight.w900,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 20),
                    isCompact
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              FilledButton.icon(
                                onPressed: () => Navigator.pop(dialogContext, true),
                                icon: const Icon(Icons.publish_rounded),
                                label: const Text('Publicar para el cliente'),
                              ),
                              const SizedBox(height: 6),
                              TextButton(
                                onPressed: () => Navigator.pop(dialogContext, false),
                                child: const Text('Cancelar'),
                              ),
                            ],
                          )
                        : Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton(
                          onPressed: () => Navigator.pop(dialogContext, false),
                          child: const Text('Cancelar'),
                        ),
                        const SizedBox(width: 10),
                        FilledButton.icon(
                          onPressed: () => Navigator.pop(dialogContext, true),
                          icon: const Icon(Icons.publish_rounded),
                          label: const Text('Publicar para el cliente'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
    final finalParts = partRows
        .map((row) => row.toLine())
        .where((row) => row.name.isNotEmpty)
        .toList();
    final finalUpdates = updateRows
        .map((row) => row.toUpdate())
        .whereType<ClientServiceUpdate>()
        .toList();
    final finalLabor = laborRows
        .map((row) => row.toLine())
        .where((row) => row.description.isNotEmpty || row.priceCents > 0)
        .toList();
    if (saved != true) {
      // Salir de la orden nunca descarta el trabajo del administrador. Se
      // guarda como borrador privado; el cliente solo lo verá cuando se pulse
      // "Publicar para el cliente".
      final hasDraft =
          mechanic.text.trim().isNotEmpty ||
          mileage.text.trim().isNotEmpty ||
          diagnosis.text.trim().isNotEmpty ||
          finalParts.isNotEmpty ||
          finalLabor.isNotEmpty ||
          finalUpdates.isNotEmpty ||
          photos.isNotEmpty;
      if (hasDraft) {
        try {
          await _store.saveServiceReport(
            appointment,
            ClientServiceReport(
              published: report.published,
              mileage: mileage.text.trim(),
              mechanicName: mechanic.text.trim(),
              diagnosis: diagnosis.text.trim(),
              parts: finalParts,
              labor: finalLabor,
              photosBase64: photos.map(base64Encode).toList(),
              updates: finalUpdates,
            ),
          );
          await _load();
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Borrador guardado. Puedes continuar después.')),
            );
          }
        } on AppointmentPersistenceException {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('No se pudo guardar el borrador.')),
            );
          }
        }
      }
      for (final row in partRows) {
        row.dispose();
      }
      for (final row in laborRows) {
        row.dispose();
      }
      for (final row in updateRows) {
        row.dispose();
      }
      mechanic.dispose();
      mileage.dispose();
      diagnosis.dispose();
      return false;
    }
    try {
      await _store.saveServiceReport(
        appointment,
        ClientServiceReport(
          published: true,
          mileage: mileage.text.trim(),
          mechanicName: mechanic.text.trim(),
          diagnosis: diagnosis.text.trim(),
          parts: finalParts,
          labor: finalLabor,
          photosBase64: photos.map(base64Encode).toList(),
          updates: finalUpdates,
        ),
      );
      await _load();
      return true;
    } on AppointmentPersistenceException {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No se pudo publicar la orden. Inténtalo de nuevo.'),
          ),
        );
      return false;
    } finally {
      for (final row in partRows) {
        row.dispose();
      }
      for (final row in laborRows) {
        row.dispose();
      }
      for (final row in updateRows) {
        row.dispose();
      }
      mechanic.dispose();
      mileage.dispose();
      diagnosis.dispose();
    }
  }

  List<ClientServiceReportLine> _reportParts(String value) => value
      .split('\n')
      .map((line) => line.split('|').map((value) => value.trim()).toList())
      .where((data) => data.isNotEmpty && data.first.isNotEmpty)
      .map(
        (data) => ClientServiceReportLine(
          name: data.first,
          brand: data.length > 1 ? data[1] : '',
          quantity: data.length > 2 ? int.tryParse(data[2]) ?? 1 : 1,
          unitPriceCents:
              (data.length > 3 ? int.tryParse(data[3]) ?? 0 : 0) * 100,
        ),
      )
      .toList();

  List<ClientServiceLaborLine> _reportLabor(String value) => value
      .split('\n')
      .map((line) => line.split('|').map((value) => value.trim()).toList())
      .where((data) => data.isNotEmpty && data.first.isNotEmpty)
      .map(
        (data) => ClientServiceLaborLine(
          description: data.first,
          priceCents: (data.length > 1 ? int.tryParse(data[1]) ?? 0 : 0) * 100,
        ),
      )
      .toList();

  /// Vista tipo documento: se actualiza mientras se escriben repuestos o
  /// mano de obra y siempre muestra los subtotales y el total final.
  Widget _liveReportTable(
    List<ClientServiceReportLine> parts,
    List<ClientServiceLaborLine> labor,
  ) {
    final partsTotal = parts.fold<int>(
      0,
      (sum, item) => sum + item.subtotalCents,
    );
    final laborTotal = labor.fold<int>(0, (sum, item) => sum + item.priceCents);
    final total = partsTotal + laborTotal;
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: const Color(0xFF151B22),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: widget.brand.accentColor.withValues(alpha: .55),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(11),
            decoration: BoxDecoration(
              color: widget.brand.accentColor.withValues(alpha: .16),
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(11),
              ),
            ),
            child: const Text(
              'Vista previa de la orden',
              style: TextStyle(fontWeight: FontWeight.w900),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(10),
            child: Table(
              columnWidths: const {
                0: FlexColumnWidth(3),
                1: FlexColumnWidth(1.5),
                2: FlexColumnWidth(1),
                3: FlexColumnWidth(1.4),
                4: FlexColumnWidth(1.5),
              },
              border: TableBorder.all(color: const Color(0xFF46515C)),
              defaultVerticalAlignment: TableCellVerticalAlignment.middle,
              children: [
                _documentTableRow(const [
                  'Repuesto',
                  'Marca',
                  'Cant.',
                  'V. unitario',
                  'Subtotal',
                ], header: true),
                if (parts.isEmpty)
                  _documentTableRow(const ['Sin repuestos', '—', '—', '—', '—'])
                else
                  for (final item in parts)
                    _documentTableRow([
                      item.name,
                      item.brand.isEmpty ? '—' : item.brand,
                      '${item.quantity}',
                      commerceMoney(item.unitPriceCents),
                      commerceMoney(item.subtotalCents),
                    ]),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Text(
              'Mano de obra: ${labor.isEmpty ? 'sin registros' : labor.map((item) => '${item.description} (${commerceMoney(item.priceCents)})').join(' · ')}',
              style: const TextStyle(fontSize: 12),
            ),
          ),
          const SizedBox(height: 9),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              children: [
                _documentTotal('Subtotal repuestos', partsTotal),
                _documentTotal('Subtotal mano de obra', laborTotal),
                const Divider(),
                _documentTotal('VALOR TOTAL A PAGAR', total, prominent: true),
              ],
            ),
          ),
        ],
      ),
    );
  }

  TableRow _documentTableRow(List<String> values, {bool header = false}) =>
      TableRow(
        decoration: BoxDecoration(
          color: header
              ? widget.brand.accentColor.withValues(alpha: .20)
              : null,
        ),
        children: values
            .map(
              (value) => Padding(
                padding: const EdgeInsets.all(7),
                child: Text(
                  value,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: header ? FontWeight.w900 : FontWeight.w500,
                  ),
                ),
              ),
            )
            .toList(),
      );

  Widget _documentTotal(String label, int cents, {bool prominent = false}) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  fontWeight: prominent ? FontWeight.w900 : FontWeight.w700,
                ),
              ),
            ),
            Text(
              commerceMoney(cents),
              style: TextStyle(
                color: prominent ? widget.brand.accentColor : null,
                fontSize: prominent ? 20 : 14,
                fontWeight: FontWeight.w900,
              ),
            ),
          ],
        ),
      );

  ClientAppointment? get _selectedService {
    for (final item in _appointments) {
      if (item.id == _selectedServiceId) return item;
    }
    return _appointments.isEmpty ? null : _appointments.first;
  }

  Color _serviceStageColor(String stage) => switch (stage) {
    'En diagnóstico' => const Color(0xFF46A6FF),
    'En reparación' => const Color(0xFF12CFE0),
    'Lista para entregar' => const Color(0xFF20C77A),
    'Entregada' => const Color(0xFF65E878),
    'Pruebas finales' => const Color(0xFFA96DFF),
    _ => const Color(0xFFFFB020),
  };

  Future<void> _changeServiceStage(ClientAppointment item, String stage) async {
    if ((stage == 'Lista para entregar' || stage == 'Entregada') &&
        !item.serviceReport.published) {
      final published = await _editServiceReport(item);
      if (!published) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Publica primero la orden detallada para informar al cliente.',
              ),
            ),
          );
        }
        return;
      }
      await _load();
      item = _appointments.firstWhere(
        (current) => current.id == item.id,
        orElse: () => item,
      );
    }
    await _store.updateAppointmentStage(
      item,
      stage,
      mechanicName: item.mechanicName,
    );
    await _load();
  }

  Future<void> _confirmDelivery(ClientAppointment item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Confirmar entrega de moto'),
        content: Text(
          '¿Confirmas que ${item.motorcycleName} fue entregada al cliente? El cliente verá el estado “Entregada” y la orden quedará registrada en el historial del taller.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancelar'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(dialogContext, true),
            icon: const Icon(Icons.assignment_turned_in_rounded),
            label: const Text('Confirmar entrega'),
          ),
        ],
      ),
    );
    if (confirmed == true) await _changeServiceStage(item, 'Entregada');
  }

  Future<void> _showDeliveredRegistry() => showModalBottomSheet<void>(
    context: context,
    backgroundColor: const Color(0xFF1B2229),
    builder: (context) => SafeArea(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
        children: [
          Center(
            child: Container(
              width: 38,
              height: 4,
              margin: const EdgeInsets.only(bottom: 18),
              decoration: BoxDecoration(
                color: const Color(0xFF9AA5B0),
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
          const Text(
            'Registro de motos entregadas',
            style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900),
          ),
          const SizedBox(height: 5),
          const Text(
            'Servicios finalizados y entregados al cliente.',
            style: TextStyle(color: Color(0xFFB5BEC8)),
          ),
          const SizedBox(height: 16),
          for (final item in _deliveredAppointments)
            Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF242C34),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFF3A4652)),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.assignment_turned_in_rounded,
                    color: Color(0xFF65E878),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.motorcycleName,
                          style: const TextStyle(fontWeight: FontWeight.w900),
                        ),
                        Text(
                          '${item.clientName.isEmpty ? 'Cliente' : item.clientName} · ${_agendaDate(item.date)}',
                          style: const TextStyle(
                            color: Color(0xFFB5BEC8),
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_canDeleteDelivered(item))
                    IconButton(
                      tooltip: 'Eliminar entrega antigua',
                      onPressed: () => _deleteDeliveredRecord(item),
                      icon: const Icon(
                        Icons.delete_outline_rounded,
                        color: Color(0xFFFF747B),
                      ),
                    )
                  else
                    const Text(
                      'Protegida 7 días',
                      style: TextStyle(color: Color(0xFFAEB8C2), fontSize: 11),
                    ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF65E878).withValues(alpha: .14),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: const Text(
                      'Entregada',
                      style: TextStyle(
                        color: Color(0xFF65E878),
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    ),
  );

  Future<void> _showServiceHistory() async {
    final search = TextEditingController();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1B2229),
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) {
          final query = search.text.trim().toLowerCase();
          final matches = _deliveredAppointments.where((item) {
            final source =
                '${item.clientName} ${item.motorcycleName} ${item.notes} ${item.serviceType}'
                    .toLowerCase();
            return query.isEmpty || source.contains(query);
          }).toList();
          return SafeArea(
            child: DraggableScrollableSheet(
              expand: false,
              initialChildSize: .9,
              minChildSize: .55,
              maxChildSize: .96,
              builder: (context, scrollController) => ListView(
                controller: scrollController,
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
                children: [
                  const Center(child: Icon(Icons.history_rounded, size: 35)),
                  const SizedBox(height: 12),
                  const Text(
                    'Historial de servicios',
                    style: TextStyle(fontSize: 23, fontWeight: FontWeight.w900),
                  ),
                  const SizedBox(height: 5),
                  const Text(
                    'Busca por cliente, moto, placa o servicio y conserva sus soportes.',
                    style: TextStyle(color: Color(0xFFB5BEC8)),
                  ),
                  const SizedBox(height: 15),
                  TextField(
                    controller: search,
                    onChanged: (_) => setSheetState(() {}),
                    decoration: const InputDecoration(
                      hintText: 'Buscar cliente, moto o placa...',
                      prefixIcon: Icon(Icons.search_rounded),
                    ),
                  ),
                  const SizedBox(height: 15),
                  if (matches.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(24),
                      child: Center(
                        child: Text(
                          'No se encontraron servicios entregados.',
                          style: TextStyle(color: Color(0xFFB5BEC8)),
                        ),
                      ),
                    )
                  else
                    for (final item in matches) _historyServiceCard(item),
                ],
              ),
            ),
          );
        },
      ),
    );
    search.dispose();
  }

  Widget _historyServiceCard(ClientAppointment item) => Container(
    margin: const EdgeInsets.only(bottom: 10),
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: const Color(0xFF242C34),
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: const Color(0xFF3A4652)),
    ),
    child: Column(
      children: [
        Row(
          children: [
            const Icon(
              Icons.assignment_turned_in_rounded,
              color: Color(0xFF65E878),
            ),
            const SizedBox(width: 11),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.motorcycleName,
                    style: const TextStyle(fontWeight: FontWeight.w900),
                  ),
                  Text(
                    '${item.clientName.isEmpty ? 'Cliente' : item.clientName} · ${_agendaDate(item.date)}',
                    style: const TextStyle(
                      color: Color(0xFFB5BEC8),
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            const Icon(Icons.check_circle_rounded, color: Color(0xFF65E878)),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 5,
          runSpacing: 4,
          children: [
            TextButton.icon(
              onPressed: () => _showHistoryDetails(item),
              icon: const Icon(Icons.article_outlined, size: 18),
              label: const Text('Ver soporte'),
            ),
            TextButton.icon(
              onPressed: () => _printServiceReport(item),
              icon: const Icon(Icons.print_outlined, size: 18),
              label: const Text('Imprimir'),
            ),
            TextButton.icon(
              onPressed: () => _sendServiceReportToClient(item),
              icon: const Icon(Icons.send_outlined, size: 18),
              label: const Text('Enviar al cliente'),
            ),
            if (_canDeleteDelivered(item))
              IconButton(
                tooltip: 'Eliminar entrega antigua',
                onPressed: () => _deleteDeliveredRecord(item),
                icon: const Icon(
                  Icons.delete_outline_rounded,
                  color: Color(0xFFFF747B),
                ),
              ),
          ],
        ),
      ],
    ),
  );

  Future<Uint8List> _serviceReportPdf(ClientAppointment item) =>
      ServiceReportPdfService().build(
        appointment: item,
        workshopName: widget.brand.name,
      );

  Future<void> _printServiceReport(ClientAppointment item) async {
    final bytes = await _serviceReportPdf(item);
    await Printing.layoutPdf(onLayout: (_) async => bytes);
  }

  Future<void> _shareServiceReport(ClientAppointment item) async {
    final bytes = await _serviceReportPdf(item);
    await Printing.sharePdf(
      bytes: bytes,
      filename: 'orden_servicio_${item.id}.pdf',
    );
  }

  /// Abre el directorio del taller para que el administrador elija al cliente
  /// antes de enviarle el PDF directamente por el chat interno.
  Future<void> _sendServiceReportToClient(ClientAppointment item) async {
    List<WorkshopClientRecord> clients;
    try {
      clients = await WorkshopClientsService().list(widget.workshopId);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No fue posible cargar los clientes.')),
        );
      }
      return;
    }
    if (!mounted) return;
    final search = TextEditingController(text: item.clientName);
    final selected = await showModalBottomSheet<WorkshopClientRecord>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF151B21),
      builder: (sheetContext) => SafeArea(
        child: StatefulBuilder(
          builder: (context, setSheetState) {
            final query = search.text.trim().toLowerCase();
            final matches = clients.where((client) {
              final searchable =
                  '${client.fullName} ${client.email} ${client.phone}'
                      .toLowerCase();
              return query.isEmpty || searchable.contains(query);
            }).toList();
            return SizedBox(
              height: MediaQuery.sizeOf(context).height * .72,
              child: Column(
                children: [
                  Container(
                    width: 42,
                    height: 4,
                    margin: const EdgeInsets.only(top: 12, bottom: 14),
                    decoration: BoxDecoration(
                      color: const Color(0xFF9FAAB6),
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                  const ListTile(
                    leading: Icon(Icons.person_search_outlined),
                    title: Text(
                      'Enviar soporte a un cliente',
                      style: TextStyle(fontWeight: FontWeight.w900),
                    ),
                    subtitle: Text('Busca por nombre, correo o teléfono.'),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 4, 18, 10),
                    child: TextField(
                      controller: search,
                      autofocus: true,
                      onChanged: (_) => setSheetState(() {}),
                      decoration: const InputDecoration(
                        prefixIcon: Icon(Icons.search_rounded),
                        hintText: 'Buscar cliente…',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  Expanded(
                    child: matches.isEmpty
                        ? const Center(child: Text('No encontramos clientes.'))
                        : ListView.separated(
                            itemCount: matches.length,
                            separatorBuilder: (_, _) =>
                                const Divider(height: 1),
                            itemBuilder: (_, index) {
                              final client = matches[index];
                              return ListTile(
                                leading: CircleAvatar(
                                  child: Text(
                                    client.fullName.isEmpty
                                        ? 'C'
                                        : client.fullName[0].toUpperCase(),
                                  ),
                                ),
                                title: Text(client.fullName),
                                subtitle: Text(
                                  [client.email, client.phone]
                                      .where((value) => value.isNotEmpty)
                                      .join(' · '),
                                ),
                                trailing: const Icon(Icons.send_outlined),
                                onTap: () =>
                                    Navigator.pop(sheetContext, client),
                              );
                            },
                          ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
    search.dispose();
    if (selected == null || !mounted) return;
    try {
      final bytes = await _serviceReportPdf(item);
      final chat = ChatRepository();
      final conversationId = await chat.openWorkshopConversation(
        workshopId: widget.workshopId,
        clientId: selected.userId,
      );
      await chat.sendAttachment(
        conversationId: conversationId,
        bytes: bytes,
        fileName: 'orden_servicio_${item.id}.pdf',
        mimeType: 'application/pdf',
        body:
            'Te compartimos el soporte del servicio de ${item.motorcycleName}.',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Soporte enviado a ${selected.fullName}.')),
      );
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No fue posible enviar el soporte.')),
        );
      }
    }
  }

  Future<void> _showHistoryDetails(
    ClientAppointment item,
  ) => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF151B21),
    builder: (context) => SafeArea(
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: .85,
        minChildSize: .55,
        maxChildSize: .96,
        builder: (context, scrollController) => ListView(
          controller: scrollController,
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
          children: [
            Text(
              'Soporte · ${item.motorcycleName}',
              style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w900),
            ),
            const SizedBox(height: 6),
            Text(
              '${item.clientName.isEmpty ? 'Cliente' : item.clientName} · ${_agendaDate(item.date)}',
              style: const TextStyle(color: Color(0xFFB5BEC8)),
            ),
            const SizedBox(height: 16),
            _serviceReportArea(item, item.serviceReport),
            const SizedBox(height: 16),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                FilledButton.icon(
                  onPressed: () => _sendServiceReportToClient(item),
                  icon: const Icon(Icons.send_outlined),
                  label: const Text('Enviar al cliente'),
                ),
                OutlinedButton.icon(
                  onPressed: () => _shareServiceReport(item),
                  icon: const Icon(Icons.download_outlined),
                  label: const Text('Descargar'),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );

  bool _canDeleteDelivered(ClientAppointment item) =>
      DateTime.now().difference(item.updatedAt ?? item.startsAt) >=
      const Duration(days: 7);

  Future<void> _deleteDeliveredRecord(ClientAppointment item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Eliminar entrega antigua'),
        content: Text(
          'Se eliminará el registro de ${item.motorcycleName}, su orden y su factura. Esta acción no se puede deshacer.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancelar'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFD94A54),
            ),
            icon: const Icon(Icons.delete_forever_outlined),
            label: const Text('Eliminar definitivamente'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await _store.deleteDeliveredAppointment(item);
      if (!mounted) return;
      Navigator.of(context).pop();
      await _load();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Entrega antigua eliminada.')),
      );
    } on DeliveredAppointmentDeletionNotAllowedException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Esta entrega estará protegida durante 7 días.'),
          ),
        );
      }
    } on AppointmentPersistenceException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No se pudo eliminar la entrega.')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) => _modernServiceDashboard(context);

  Widget _modernServiceDashboard(BuildContext context) {
    final selected = _selectedService;
    final diagnostic = _appointments
        .where((item) => item.serviceStage == 'En diagnóstico')
        .length;
    final repairing = _appointments
        .where((item) => item.serviceStage == 'En reparación')
        .length;
    final testing = _appointments
        .where((item) => item.serviceStage == 'Pruebas finales')
        .length;
    final ready = _appointments
        .where((item) => item.serviceStage == 'Lista para entregar')
        .length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              Icons.handyman_rounded,
              color: widget.brand.accentColor,
              size: 29,
            ),
            const SizedBox(width: 10),
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Servicio técnico',
                    style: TextStyle(fontSize: 27, fontWeight: FontWeight.w900),
                  ),
                  Text(
                    'Órdenes de reparación y avances en tiempo real',
                    style: TextStyle(color: Color(0xFFADB4BD)),
                  ),
                ],
              ),
            ),
            IconButton(
              onPressed: _load,
              tooltip: 'Actualizar órdenes',
              icon: const Icon(Icons.refresh_rounded),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            _serviceMetric(
              Icons.biotech_outlined,
              'En diagnóstico',
              diagnostic,
              const Color(0xFF46A6FF),
            ),
            _serviceMetric(
              Icons.inventory_2_outlined,
              'Esperando repuesto',
              _appointments
                  .where((item) => item.serviceStage == 'Esperando repuesto')
                  .length,
              const Color(0xFFFFA726),
            ),
            _serviceMetric(
              Icons.build_circle_outlined,
              'En reparación',
              repairing,
              const Color(0xFF12CFE0),
            ),
            _serviceMetric(
              Icons.verified_rounded,
              'Listas para entregar',
              ready,
              const Color(0xFF20C77A),
            ),
            InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: _deliveredAppointments.isEmpty
                  ? null
                  : _showServiceHistory,
              child: _serviceMetric(
                Icons.assignment_turned_in_rounded,
                'Entregadas',
                _deliveredAppointments.length,
                const Color(0xFF65E878),
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        if (selected == null)
          _serviceEmpty()
        else
          LayoutBuilder(
            builder: (context, constraints) {
              final list = _serviceOrders();
              final detail = _serviceOrderDetail(selected, testing);
              if (constraints.maxWidth < 980)
                return Column(
                  children: [list, const SizedBox(height: 14), detail],
                );
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(width: 370, child: list),
                  const SizedBox(width: 14),
                  Expanded(child: detail),
                ],
              );
            },
          ),
      ],
    );
  }

  Widget _serviceMetric(
    IconData icon,
    String label,
    int value,
    Color color,
  ) => Container(
    width: 214,
    padding: const EdgeInsets.all(15),
    decoration: BoxDecoration(
      color: color.withValues(alpha: .13),
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: color.withValues(alpha: .58)),
    ),
    child: Row(
      children: [
        Icon(icon, color: color, size: 28),
        const SizedBox(width: 12),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$value',
              style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w900),
            ),
            Text(
              label,
              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12),
            ),
          ],
        ),
      ],
    ),
  );

  Widget _serviceEmpty() => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(36),
    decoration: BoxDecoration(
      color: const Color(0xEE1B2027),
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: const Color(0xFF3B4550)),
    ),
    child: const Column(
      children: [
        Icon(Icons.two_wheeler_rounded, size: 48, color: Color(0xFF9EA6B0)),
        SizedBox(height: 12),
        Text(
          'No hay motos en servicio',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900),
        ),
        SizedBox(height: 4),
        Text(
          'Las citas aceptadas aparecerán aquí para iniciar su seguimiento.',
          style: TextStyle(color: Color(0xFFB0B7C0)),
        ),
      ],
    ),
  );

  Widget _serviceOrders() {
    final visible = _filteredServiceAppointments;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: _serviceBox(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Motos en taller',
                  style: TextStyle(fontSize: 19, fontWeight: FontWeight.w900),
                ),
              ),
              Text(
                '${visible.length} de ${_appointments.length}',
                style: const TextStyle(color: Color(0xFF9FA8B2), fontSize: 12),
              ),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _serviceSearch,
            decoration: InputDecoration(
              hintText: 'Buscar cliente, moto, placa o teléfono…',
              prefixIcon: const Icon(Icons.search_rounded),
              suffixIcon: _serviceSearch.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: 'Limpiar búsqueda',
                      icon: const Icon(Icons.close_rounded),
                      onPressed: _serviceSearch.clear,
                    ),
              filled: true,
              fillColor: const Color(0xFF20262E),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
            ),
          ),
          const SizedBox(height: 9),
          DropdownButtonFormField<String>(
            value: _serviceStageFilter,
            decoration: const InputDecoration(
              labelText: 'Filtrar por estado',
              prefixIcon: Icon(Icons.filter_list_rounded),
            ),
            items:
                [
                      'Todas',
                      ...clientServiceStages.where(
                        (stage) => stage != 'Entregada',
                      ),
                    ]
                    .map(
                      (stage) =>
                          DropdownMenuItem(value: stage, child: Text(stage)),
                    )
                    .toList(),
            onChanged: (value) =>
                setState(() => _serviceStageFilter = value ?? 'Todas'),
          ),
          const SizedBox(height: 12),
          if (visible.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 28),
              child: Center(
                child: Text('No hay motos que coincidan con la búsqueda.'),
              ),
            )
          else
            for (final item in visible) _serviceOrderTile(item),
        ],
      ),
    );
  }

  Widget _serviceOrderTile(ClientAppointment item) {
    final selected = item.id == _selectedServiceId;
    final color = _serviceStageColor(item.serviceStage);
    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: InkWell(
        borderRadius: BorderRadius.circular(13),
        onTap: () => setState(() => _selectedServiceId = item.id),
        child: Ink(
          padding: const EdgeInsets.all(11),
          decoration: BoxDecoration(
            color: selected
                ? widget.brand.accentColor.withValues(alpha: .15)
                : const Color(0xFF222831),
            borderRadius: BorderRadius.circular(13),
            border: Border.all(
              color: selected
                  ? widget.brand.accentColor
                  : const Color(0xFF3A424C),
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 58,
                height: 58,
                decoration: BoxDecoration(
                  color: const Color(0xFF111820),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  Icons.two_wheeler_rounded,
                  color: widget.brand.accentColor,
                  size: 34,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.clientName.isEmpty
                          ? 'Cliente registrado'
                          : item.clientName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w900),
                    ),
                    Text(
                      item.motorcycleName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFFCCD2D9),
                        fontSize: 12,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${_daysInWorkshop(item)} día${_daysInWorkshop(item) == 1 ? '' : 's'} en taller · Ingreso ${_agendaDate(item.date)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFF9DA8B4),
                        fontSize: 11,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: color.withValues(alpha: .17),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        item.serviceStage,
                        style: TextStyle(
                          color: color,
                          fontSize: 10,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  BoxDecoration _serviceBox() => BoxDecoration(
    color: const Color(0xEE1A2028),
    borderRadius: BorderRadius.circular(16),
    border: Border.all(color: const Color(0xFF36414C)),
  );

  Widget _serviceOrderDetail(ClientAppointment item, int testing) {
    final report = item.serviceReport;
    final color = _serviceStageColor(item.serviceStage);
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: _serviceBox(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.assignment_rounded),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  'Orden de servicio · ${item.id.isEmpty ? 'NUEVA' : item.id.substring(0, item.id.length < 8 ? item.id.length : 8).toUpperCase()}',
                  style: const TextStyle(
                    fontSize: 19,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: .18),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Text(
                  item.serviceStage,
                  style: TextStyle(
                    color: color,
                    fontWeight: FontWeight.w900,
                    fontSize: 11,
                  ),
                ),
              ),
            ],
          ),
          const Divider(height: 26),
          LayoutBuilder(
            builder: (context, constraints) {
              final info = _serviceIdentity(item);
              final status = _serviceProgress(item);
              if (constraints.maxWidth < 650)
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [info, const SizedBox(height: 16), status],
                );
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: info),
                  const SizedBox(width: 20),
                  Expanded(child: status),
                ],
              );
            },
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              if (item.status == 'Solicitada')
                FilledButton.icon(
                  onPressed: () async {
                    await _store.decideAppointment(item, accept: true);
                    await _load();
                  },
                  icon: const Icon(Icons.check_rounded),
                  label: const Text('Aceptar cita'),
                ),
              OutlinedButton.icon(
                onPressed: () => _showMotorcycleHistory(item),
                icon: const Icon(Icons.history_rounded),
                label: const Text('Historial de esta moto'),
              ),
              FilledButton.icon(
                onPressed: () => _editServiceReport(item),
                icon: Icon(
                  report.published
                      ? Icons.article_outlined
                      : Icons.edit_note_rounded,
                ),
                label: Text(
                  report.published
                      ? 'Ver / editar orden detallada'
                      : 'Completar orden detallada',
                ),
              ),
              if (item.serviceStage != 'Lista para entregar' &&
                  item.serviceStage != 'Entregada')
                FilledButton.icon(
                  onPressed: () =>
                      _changeServiceStage(item, 'Lista para entregar'),
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF20C77A),
                    foregroundColor: Colors.black,
                  ),
                  icon: const Icon(Icons.verified_rounded),
                  label: const Text('Marcar lista para entregar'),
                ),
              if (item.serviceStage == 'Lista para entregar')
                FilledButton.icon(
                  onPressed: () => _confirmDelivery(item),
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF65E878),
                    foregroundColor: Colors.black,
                  ),
                  icon: const Icon(Icons.assignment_turned_in_rounded),
                  label: const Text('Confirmar entrega al cliente'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _showMotorcycleHistory(ClientAppointment appointment) async {
    final history = _deliveredAppointments
        .where(
          (item) =>
              item.motorcycleId == appointment.motorcycleId ||
              (item.motorcycleId.isEmpty &&
                  item.motorcycleName == appointment.motorcycleName),
        )
        .toList();
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF171D24),
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: 460,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 6, 20, 22),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Historial · ${appointment.motorcycleName}',
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w900,
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  'Servicios entregados anteriormente para esta moto.',
                  style: TextStyle(color: Color(0xFFB6C0C9)),
                ),
                const SizedBox(height: 14),
                Expanded(
                  child: history.isEmpty
                      ? const Center(
                          child: Text(
                            'Esta moto aún no tiene servicios entregados.',
                          ),
                        )
                      : ListView.separated(
                          itemCount: history.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 9),
                          itemBuilder: (context, index) {
                            final item = history[index];
                            return ListTile(
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                                side: const BorderSide(
                                  color: Color(0xFF3C4854),
                                ),
                              ),
                              leading: const CircleAvatar(
                                child: Icon(Icons.verified_rounded),
                              ),
                              title: Text(item.serviceType),
                              subtitle: Text(
                                '${_agendaDate(item.date)} · ${item.serviceReport.mechanicName.isEmpty ? 'Sin mecánico registrado' : item.serviceReport.mechanicName}',
                              ),
                              trailing: const Icon(Icons.chevron_right_rounded),
                              onTap: () {
                                Navigator.pop(sheetContext);
                                _showHistoryDetails(item);
                              },
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _serviceIdentity(ClientAppointment item) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Container(
        width: 132,
        height: 92,
        decoration: BoxDecoration(
          color: const Color(0xFF101720),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: widget.brand.accentColor.withValues(alpha: .4),
          ),
        ),
        child: Icon(
          Icons.two_wheeler_rounded,
          color: widget.brand.accentColor,
          size: 60,
        ),
      ),
      const SizedBox(width: 13),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              item.motorcycleName,
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w900),
            ),
            const SizedBox(height: 5),
            Text(
              'Cliente: ${item.clientName.isEmpty ? 'Cliente registrado' : item.clientName}',
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            if (item.clientPhone.isNotEmpty)
              Text(
                item.clientPhone,
                style: const TextStyle(color: Color(0xFFC1C8D0)),
              ),
            if (item.clientEmail.isNotEmpty)
              Text(
                item.clientEmail,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Color(0xFFC1C8D0)),
              ),
            Text(
              'Ingreso: ${_agendaDate(item.date)} · ${item.time}',
              style: const TextStyle(color: Color(0xFFAAB3BD), fontSize: 12),
            ),
            Text(
              '${_daysInWorkshop(item)} día${_daysInWorkshop(item) == 1 ? '' : 's'} en taller',
              style: TextStyle(
                color: _daysInWorkshop(item) >= 7
                    ? const Color(0xFFFFB020)
                    : const Color(0xFFB5C0CA),
                fontWeight: FontWeight.w800,
                fontSize: 12,
              ),
            ),
          ],
        ),
      ),
    ],
  );

  Widget _serviceProgress(ClientAppointment item) {
    const stages = [
      'Moto recibida',
      'En diagnóstico',
      'Esperando repuesto',
      'En reparación',
      'Pruebas finales',
      'Lista para entregar',
      'Entregada',
    ];
    final current = stages
        .indexOf(item.serviceStage)
        .clamp(0, stages.length - 1);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Avance del servicio',
          style: TextStyle(fontWeight: FontWeight.w900),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            for (var index = 0; index < stages.length; index++)
              Expanded(
                child: Column(
                  children: [
                    Icon(
                      index <= current
                          ? Icons.check_circle_rounded
                          : Icons.radio_button_unchecked_rounded,
                      color: index <= current
                          ? widget.brand.accentColor
                          : const Color(0xFF7F8995),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      stages[index].replaceFirst('Moto ', ''),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 10,
                        color: index <= current
                            ? Colors.white
                            : const Color(0xFF9EA7B0),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<String>(
          value: clientServiceStages.contains(item.serviceStage)
              ? item.serviceStage
              : clientServiceStages.first,
          decoration: const InputDecoration(
            labelText: 'Estado actual',
            prefixIcon: Icon(Icons.route_rounded),
          ),
          items: clientServiceStages
              .map(
                (stage) => DropdownMenuItem(value: stage, child: Text(stage)),
              )
              .toList(),
          onChanged: (stage) {
            if (stage != null) _changeServiceStage(item, stage);
          },
        ),
        const SizedBox(height: 9),
        DropdownButtonFormField<String>(
          value:
              _mechanics.any((mechanic) => mechanic.name == item.mechanicName)
              ? item.mechanicName
              : '',
          decoration: const InputDecoration(
            labelText: 'Mecánico asignado',
            prefixIcon: Icon(Icons.engineering_outlined),
          ),
          items: [
            const DropdownMenuItem(value: '', child: Text('Sin asignar')),
            ..._mechanics
                .where((mechanic) => mechanic.active)
                .map(
                  (mechanic) => DropdownMenuItem(
                    value: mechanic.name,
                    child: Text(mechanic.name),
                  ),
                ),
          ],
          onChanged: (name) async {
            await _store.updateAppointmentStage(
              item,
              item.serviceStage,
              mechanicName: name ?? '',
            );
            await _load();
          },
        ),
      ],
    );
  }

  Widget _serviceIntakeArea(ClientAppointment item) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: const Color(0xFF182027),
      borderRadius: BorderRadius.circular(13),
      border: Border.all(color: const Color(0xFF36424E)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Row(
          children: [
            Icon(Icons.assignment_outlined),
            SizedBox(width: 8),
            Text(
              'Ingreso y solicitud del cliente',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 18,
          runSpacing: 9,
          children: [
            _serviceIntakeLine(
              Icons.build_outlined,
              'Atención solicitada',
              item.serviceType.isEmpty ? 'No especificada' : item.serviceType,
            ),
            _serviceIntakeLine(
              Icons.engineering_outlined,
              'Preferencia de mecánico',
              item.requestedMechanicName.isEmpty
                  ? 'Sin preferencia'
                  : item.requestedMechanicName,
            ),
            _serviceIntakeLine(
              Icons.calendar_today_outlined,
              'Recibida',
              '${_agendaDate(item.date)} · ${item.time}',
            ),
          ],
        ),
        if (item.notes.trim().isNotEmpty) ...[
          const SizedBox(height: 12),
          const Text(
            'Motivo / observación del cliente',
            style: TextStyle(fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 4),
          Text(item.notes, style: const TextStyle(color: Color(0xFFCFD6DD))),
        ],
      ],
    ),
  );

  Widget _serviceIntakeLine(
    IconData icon,
    String label,
    String value,
  ) => SizedBox(
    width: 210,
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 17, color: const Color(0xFFADB9C5)),
        const SizedBox(width: 7),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: const TextStyle(color: Color(0xFF9DA8B4), fontSize: 11),
              ),
              Text(value, style: const TextStyle(fontWeight: FontWeight.w700)),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _serviceReportArea(
    ClientAppointment item,
    ClientServiceReport report,
  ) => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: const Color(0xFF131A21),
      borderRadius: BorderRadius.circular(13),
      border: Border.all(color: const Color(0xFF36424E)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(Icons.fact_check_outlined),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                'Detalle del servicio',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900),
              ),
            ),
            if (report.published)
              const Chip(label: Text('Publicado para cliente')),
          ],
        ),
        const SizedBox(height: 10),
        Text(
          report.diagnosis.isEmpty
              ? 'Aún no se ha publicado el diagnóstico. Completa la orden antes de entregar la moto.'
              : report.diagnosis,
          style: const TextStyle(color: Color(0xFFD0D6DD)),
        ),
        const SizedBox(height: 14),
        _serviceCostTable(report),
      ],
    ),
  );

  Widget _serviceCostTable(ClientServiceReport report) => Container(
    width: double.infinity,
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: const Color(0xFF3C4855)),
    ),
    child: Column(
      children: [
        const Padding(
          padding: EdgeInsets.all(10),
          child: Row(
            children: [
              Expanded(
                flex: 4,
                child: Text(
                  'Repuesto / trabajo',
                  style: TextStyle(fontWeight: FontWeight.w900),
                ),
              ),
              Expanded(
                child: Text(
                  'Cant.',
                  style: TextStyle(fontWeight: FontWeight.w900),
                ),
              ),
              Expanded(
                flex: 2,
                child: Text(
                  'Subtotal',
                  textAlign: TextAlign.right,
                  style: TextStyle(fontWeight: FontWeight.w900),
                ),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        if (report.parts.isEmpty && report.labor.isEmpty)
          const Padding(
            padding: EdgeInsets.all(12),
            child: Text(
              'Sin valores publicados todavía.',
              style: TextStyle(color: Color(0xFFAAB3BD)),
            ),
          )
        else ...[
          for (final part in report.parts)
            _costRow(
              '${part.name}${part.brand.isEmpty ? '' : ' · ${part.brand}'}',
              '${part.quantity}',
              commerceMoney(part.subtotalCents),
            ),
          for (final labor in report.labor)
            _costRow(
              labor.description,
              'M. obra',
              commerceMoney(labor.priceCents),
            ),
          Container(
            padding: const EdgeInsets.all(11),
            decoration: BoxDecoration(
              color: widget.brand.accentColor.withValues(alpha: .14),
              borderRadius: const BorderRadius.vertical(
                bottom: Radius.circular(10),
              ),
            ),
            child: Row(
              children: [
                const Expanded(
                  child: Text(
                    'VALOR TOTAL A PAGAR',
                    style: TextStyle(fontWeight: FontWeight.w900),
                  ),
                ),
                Text(
                  commerceMoney(report.totalCents),
                  style: TextStyle(
                    color: widget.brand.accentColor,
                    fontSize: 19,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    ),
  );

  Widget _costRow(String name, String quantity, String value) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    child: Row(
      children: [
        Expanded(
          flex: 4,
          child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        Expanded(child: Text(quantity)),
        Expanded(
          flex: 2,
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: const TextStyle(fontWeight: FontWeight.w800),
          ),
        ),
      ],
    ),
  );

  // Diseño anterior conservado como referencia interna; el panel moderno es
  // el que se muestra en producción.
  Widget _legacyServiceDashboard(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(18),
    decoration: BoxDecoration(
      color: const Color(0xE91A1C20),
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: const Color(0xFF363940)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.route_outlined, color: widget.brand.accentColor),
            const SizedBox(width: 10),
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Seguimiento de servicios',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900),
                  ),
                  Text(
                    'Actualiza el avance que verá el cliente en tiempo real',
                    style: TextStyle(color: Color(0xFF9EA2AA), fontSize: 12),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: 'Actualizar',
              onPressed: _load,
              icon: const Icon(Icons.refresh_rounded),
            ),
          ],
        ),
        const SizedBox(height: 14),
        if (_appointments.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Text(
              'Las nuevas citas aparecerán aquí para iniciar su seguimiento.',
              style: TextStyle(color: Color(0xFFB2B5BB)),
            ),
          )
        else
          for (final item in _appointments.reversed) ...[
            Container(
              padding: const EdgeInsets.all(13),
              decoration: BoxDecoration(
                color: const Color(0xFF202328),
                borderRadius: BorderRadius.circular(7),
              ),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final info = Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.serviceType,
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                      if (item.status == 'Solicitada')
                        Padding(
                          padding: const EdgeInsets.only(top: 5),
                          child: Chip(
                            avatar: const Icon(
                              Icons.pending_actions_rounded,
                              size: 17,
                            ),
                            label: const Text('Solicitud pendiente de aceptar'),
                            backgroundColor: const Color(0x33FFB020),
                          ),
                        ),
                      Text(
                        item.clientName.trim().isEmpty
                            ? 'Solicita: cliente registrado · ${item.motorcycleName}'
                            : 'Solicita: ${item.clientName} · ${item.motorcycleName}',
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Color(0xFFADB1B8),
                          fontSize: 12,
                        ),
                      ),
                      if (item.clientPhone.trim().isNotEmpty ||
                          item.clientEmail.trim().isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 3),
                          child: Text(
                            [item.clientPhone, item.clientEmail]
                                .where((value) => value.trim().isNotEmpty)
                                .join(' · '),
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Color(0xFF8F969F),
                              fontSize: 11,
                            ),
                          ),
                        ),
                      const SizedBox(height: 5),
                      Text(
                        '${item.date.day.toString().padLeft(2, '0')}/'
                        '${item.date.month.toString().padLeft(2, '0')}/'
                        '${item.date.year} · ${item.time}',
                        style: TextStyle(
                          color: widget.brand.accentColor,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 7),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          color: widget.brand.accentColor.withValues(
                            alpha: .09,
                          ),
                          borderRadius: BorderRadius.circular(7),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.engineering_outlined,
                              size: 17,
                              color: widget.brand.accentColor,
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: Text(
                                item.requestedMechanicName.trim().isEmpty
                                    ? 'Sin preferencia: asigna un mecánico disponible.'
                                    : 'Mecánico solicitado por el cliente: ${item.requestedMechanicName}',
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (item.notes.trim().isNotEmpty) ...[
                        const SizedBox(height: 9),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: const Color(0xFF171A1E),
                            borderRadius: BorderRadius.circular(7),
                            border: Border.all(color: const Color(0xFF343941)),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.description_outlined,
                                size: 18,
                                color: widget.brand.accentColor,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Text(
                                      'Motivo indicado por el cliente',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      item.notes,
                                      style: const TextStyle(
                                        color: Color(0xFFC3C7CD),
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  );
                  final picker = Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (item.status == 'Solicitada') ...[
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            FilledButton.icon(
                              onPressed: () async {
                                await _store.decideAppointment(
                                  item,
                                  accept: true,
                                );
                                await _load();
                              },
                              icon: const Icon(Icons.check_circle_outline),
                              label: const Text('Aceptar cita'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                      ],
                      DropdownButton<String>(
                        value: clientServiceStages.contains(item.serviceStage)
                            ? item.serviceStage
                            : clientServiceStages.first,
                        underline: const SizedBox.shrink(),
                        borderRadius: BorderRadius.circular(8),
                        items: [
                          for (final stage in clientServiceStages)
                            DropdownMenuItem(value: stage, child: Text(stage)),
                        ],
                        onChanged: (stage) async {
                          if (stage == null) return;
                          if ((stage == 'Lista para entregar' ||
                                  stage == 'Entregada') &&
                              !item.serviceReport.published) {
                            final published = await _editServiceReport(item);
                            if (!published) {
                              if (mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text(
                                      'Primero debes publicar la orden detallada para informar al cliente y marcar la moto como lista.',
                                    ),
                                  ),
                                );
                              }
                              return;
                            }
                            await _load();
                          }
                          await _store.updateAppointmentStage(
                            item,
                            stage,
                            mechanicName: item.mechanicName,
                          );
                        },
                      ),
                      DropdownButton<String>(
                        value:
                            _mechanics.any(
                              (mechanic) => mechanic.name == item.mechanicName,
                            )
                            ? item.mechanicName
                            : '',
                        isExpanded: true,
                        hint: const Text('Asignar mecánico disponible'),
                        underline: const SizedBox.shrink(),
                        items: [
                          const DropdownMenuItem(
                            value: '',
                            child: Text('Sin asignar'),
                          ),
                          for (final mechanic in _mechanics.where(
                            (mechanic) => mechanic.active,
                          ))
                            DropdownMenuItem(
                              value: mechanic.name,
                              child: Text(mechanic.name),
                            ),
                        ],
                        onChanged: (mechanicName) async {
                          await _store.updateAppointmentStage(
                            item,
                            item.serviceStage,
                            mechanicName: mechanicName ?? '',
                          );
                        },
                      ),
                      const SizedBox(height: 8),
                      OutlinedButton.icon(
                        onPressed: () => _editServiceReport(item),
                        icon: const Icon(Icons.receipt_long_outlined),
                        label: Text(
                          item.serviceReport.published
                              ? 'Editar orden publicada'
                              : 'Crear y publicar orden detallada',
                        ),
                      ),
                    ],
                  );
                  // Agenda usa una sola columna tanto en móvil como escritorio.
                  // Antes el Row recibía un ancho no acotado en escritorio y
                  // comprimía los textos hasta mostrarlos letra por letra.
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [info, const SizedBox(height: 12), picker],
                  );
                },
              ),
            ),
            const SizedBox(height: 8),
          ],
      ],
    ),
  );
}

class _WorkshopMechanicsPanel extends StatefulWidget {
  const _WorkshopMechanicsPanel({
    required this.workshopId,
    required this.brand,
  });

  final String workshopId;
  final WorkshopBrand brand;

  @override
  State<_WorkshopMechanicsPanel> createState() =>
      _WorkshopMechanicsPanelState();
}

class _WorkshopMechanicsPanelState extends State<_WorkshopMechanicsPanel> {
  final _store = WorkshopMechanicStore();
  final _feedbackStore = WorkshopFeedbackStore();
  List<WorkshopMechanic> _mechanics = const [];
  List<WorkshopFeedback> _feedback = const [];
  List<ClientAppointment> _appointments = const [];

  @override
  void initState() {
    super.initState();
    WorkshopMechanicStore.revision.addListener(_load);
    WorkshopFeedbackStore.revision.addListener(_load);
    ClientServiceStore.revision.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    WorkshopMechanicStore.revision.removeListener(_load);
    WorkshopFeedbackStore.revision.removeListener(_load);
    ClientServiceStore.revision.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final results = await Future.wait([
      _store.list(widget.workshopId, includeInactive: true),
      _feedbackStore.list(widget.workshopId),
      ClientServiceStore().listWorkshopAppointments(widget.workshopId),
    ]);
    if (!mounted) return;
    setState(() {
      _mechanics = results[0] as List<WorkshopMechanic>;
      _feedback = results[1] as List<WorkshopFeedback>;
      _appointments = (results[2] as List<ClientAppointment>)
          .where((item) => item.isOpen)
          .toList(growable: false);
    });
  }

  (double, int) _ratingFor(String mechanicName) {
    final ratings = _feedback
        .where(
          (item) =>
              item.mechanicName.trim().toLowerCase() ==
              mechanicName.trim().toLowerCase(),
        )
        .toList();
    if (ratings.isEmpty) return (0, 0);
    final average =
        ratings.fold<int>(0, (sum, item) => sum + item.rating) / ratings.length;
    return (average, ratings.length);
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Align(
        alignment: Alignment.centerRight,
        child: FilledButton.icon(
          onPressed: () => _editMechanic(),
          icon: const Icon(Icons.person_add_alt_1_rounded),
          label: const Text('Agregar mecánico'),
        ),
      ),
      const SizedBox(height: 10),
      if (_mechanics.isEmpty)
        const Center(
          child: Text(
            'Aún no has registrado mecánicos.',
            style: TextStyle(color: Color(0xFFBFC2C7)),
          ),
        )
      else
        for (var index = 0; index < _mechanics.length; index++) ...[
          _mechanicRow(_mechanics[index]),
          if (index < _mechanics.length - 1)
            const Divider(height: 1, color: Color(0xFF30343A)),
        ],
    ],
  );

  Widget _mechanicRow(WorkshopMechanic mechanic) {
    final rating = _ratingFor(mechanic.name);
    final upcoming =
        _appointments
            .where(
              (item) =>
                  item.mechanicName.trim().toLowerCase() ==
                      mechanic.name.trim().toLowerCase() &&
                  item.startsAt.isAfter(DateTime.now()),
            )
            .toList()
          ..sort((a, b) => a.startsAt.compareTo(b.startsAt));
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
      leading: _mechanicAvatar(mechanic, 52),
      title: Text(
        mechanic.name,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w900),
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            mechanic.active ? mechanic.specialty : 'Mecánico retirado',
            style: const TextStyle(color: Color(0xFFBFC2C7), fontSize: 13),
          ),
          if (upcoming.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              'Ocupado: ${upcoming.first.date.day.toString().padLeft(2, '0')}/${upcoming.first.date.month.toString().padLeft(2, '0')} · ${upcoming.first.time} · ${upcoming.first.clientName.isEmpty ? upcoming.first.motorcycleName : upcoming.first.clientName}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Color(0xFFFFB020),
                fontSize: 11,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
          const SizedBox(height: 4),
          Row(
            children: [
              ...List.generate(
                5,
                (index) => Icon(
                  index < rating.$1.round()
                      ? Icons.star_rounded
                      : Icons.star_border_rounded,
                  size: 15,
                  color: const Color(0xFFFFB547),
                ),
              ),
              const SizedBox(width: 6),
              Text(
                rating.$2 == 0
                    ? 'Sin calificaciones'
                    : '${rating.$1.toStringAsFixed(1)} (${rating.$2})',
                style: const TextStyle(color: Color(0xFFAEB3BA), fontSize: 11),
              ),
            ],
          ),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (mechanic.active)
            Tooltip(
              message: mechanic.available ? 'Disponible' : 'No disponible',
              child: Switch.adaptive(
                value: mechanic.available,
                onChanged: (value) =>
                    _store.save(mechanic.copyWith(available: value)),
              ),
            ),
          PopupMenuButton<String>(
            tooltip: 'Opciones del mecánico',
            onSelected: (action) {
              if (action == 'edit') _editMechanic(mechanic);
              if (action == 'archive') _archive(mechanic);
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: 'edit',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.edit_outlined),
                  title: Text('Editar información'),
                ),
              ),
              PopupMenuItem(
                value: 'archive',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    Icons.person_remove_outlined,
                    color: Colors.redAccent,
                  ),
                  title: Text('Retirar mecánico'),
                ),
              ),
            ],
          ),
        ],
      ),
      onTap: () => _showMechanicDetails(mechanic, rating),
    );
  }

  Widget _mechanicAvatar(WorkshopMechanic mechanic, double size) => ClipOval(
    child: SizedBox.square(
      dimension: size,
      child: mechanic.photoBytes == null
          ? ColoredBox(
              color: widget.brand.accentColor.withValues(alpha: .16),
              child: Center(
                child: Text(
                  mechanic.name.isEmpty ? '?' : mechanic.name[0].toUpperCase(),
                  style: TextStyle(
                    color: widget.brand.accentColor,
                    fontSize: size * .36,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
            )
          : Image.memory(mechanic.photoBytes!, fit: BoxFit.cover),
    ),
  );

  Future<void> _showMechanicDetails(
    WorkshopMechanic mechanic,
    (double, int) rating,
  ) => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(mechanic.name),
      content: SizedBox(
        width: 430,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _mechanicAvatar(mechanic, 88),
            const SizedBox(height: 12),
            Text(
              mechanic.specialty,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
            ),
            if (mechanic.experienceYears > 0)
              Text(
                '${mechanic.experienceYears} años de experiencia',
                style: const TextStyle(color: Color(0xFFBFC2C7)),
              ),
            const SizedBox(height: 10),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(Icons.star_rounded, color: Color(0xFFFFB547)),
                const SizedBox(width: 5),
                Text(
                  rating.$2 == 0
                      ? 'Sin calificaciones todavía'
                      : '${rating.$1.toStringAsFixed(1)} de 5 · ${rating.$2} opiniones',
                ),
              ],
            ),
            if (mechanic.bio.trim().isNotEmpty) ...[
              const SizedBox(height: 14),
              Text(mechanic.bio, textAlign: TextAlign.center),
            ],
            if (mechanic.phone.trim().isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                mechanic.phone,
                style: const TextStyle(color: Color(0xFFBFC2C7)),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cerrar'),
        ),
        FilledButton.icon(
          onPressed: () {
            Navigator.pop(context);
            _editMechanic(mechanic);
          },
          icon: const Icon(Icons.edit_outlined),
          label: const Text('Editar'),
        ),
      ],
    ),
  );

  Future<void> _archive(WorkshopMechanic mechanic) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Retirar mecánico'),
        content: Text(
          '${mechanic.name} dejará de aparecer disponible para los clientes. Su historial y calificaciones se conservarán.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Retirar'),
          ),
        ],
      ),
    );
    if (confirmed == true) await _store.archive(mechanic);
  }

  Future<void> _editMechanic([WorkshopMechanic? current]) async {
    final name = TextEditingController(text: current?.name ?? '');
    final specialty = TextEditingController(
      text: current?.specialty ?? 'Mecánica general',
    );
    final phone = TextEditingController(text: current?.phone ?? '');
    final bio = TextEditingController(text: current?.bio ?? '');
    final experience = TextEditingController(
      text: current == null || current.experienceYears == 0
          ? ''
          : current.experienceYears.toString(),
    );
    Uint8List? photoBytes = current?.photoBytes;
    String? validationMessage;
    final save = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) => AlertDialog(
          title: Text(current == null ? 'Agregar mecánico' : 'Editar mecánico'),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ClipOval(
                    child: SizedBox.square(
                      dimension: 86,
                      child: photoBytes == null
                          ? ColoredBox(
                              color: widget.brand.accentColor.withValues(
                                alpha: .16,
                              ),
                              child: Icon(
                                Icons.person_rounded,
                                size: 42,
                                color: widget.brand.accentColor,
                              ),
                            )
                          : Image.memory(photoBytes!, fit: BoxFit.cover),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: () async {
                          final result = await FilePicker.platform.pickFiles(
                            type: FileType.image,
                            withData: true,
                          );
                          final bytes = result?.files.single.bytes;
                          if (bytes == null) return;
                          if (bytes.lengthInBytes > 2 * 1024 * 1024) {
                            if (!context.mounted) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'La foto debe pesar menos de 2 MB.',
                                ),
                              ),
                            );
                            return;
                          }
                          setDialog(() => photoBytes = bytes);
                        },
                        icon: const Icon(Icons.photo_camera_outlined),
                        label: Text(
                          photoBytes == null ? 'Agregar foto' : 'Cambiar foto',
                        ),
                      ),
                      if (photoBytes != null)
                        IconButton(
                          tooltip: 'Quitar foto',
                          onPressed: () => setDialog(() => photoBytes = null),
                          icon: const Icon(Icons.delete_outline),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: name,
                    decoration: const InputDecoration(
                      labelText: 'Nombre completo',
                      prefixIcon: Icon(Icons.person_outline_rounded),
                    ),
                  ),
                  if (validationMessage != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      validationMessage!,
                      style: const TextStyle(
                        color: Color(0xFFFF8589),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  TextField(
                    controller: specialty,
                    decoration: const InputDecoration(
                      labelText: 'Especialidad',
                      prefixIcon: Icon(Icons.build_outlined),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: experience,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: 'Años de experiencia',
                            prefixIcon: Icon(Icons.workspace_premium_outlined),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: phone,
                          keyboardType: TextInputType.phone,
                          decoration: const InputDecoration(
                            labelText: 'Celular',
                            prefixIcon: Icon(Icons.phone_outlined),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: bio,
                    minLines: 3,
                    maxLines: 4,
                    decoration: const InputDecoration(
                      labelText: 'Presentación profesional',
                      hintText:
                          'Experiencia, fortalezas y tipo de motos que atiende',
                      prefixIcon: Icon(Icons.badge_outlined),
                      alignLabelWithHint: true,
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancelar'),
            ),
            FilledButton.icon(
              onPressed: () {
                final years = int.tryParse(experience.text.trim());
                final digits = phone.text.replaceAll(RegExp(r'[^0-9]'), '');
                if (name.text.trim().length < 3) {
                  setDialog(
                    () => validationMessage =
                        'Escribe el nombre completo del mecánico.',
                  );
                  return;
                }
                if (years == null || years < 0 || years > 80) {
                  setDialog(
                    () => validationMessage =
                        'Los años de experiencia deben estar entre 0 y 80.',
                  );
                  return;
                }
                if (digits.isNotEmpty &&
                    (digits.length < 7 || digits.length > 15)) {
                  setDialog(
                    () => validationMessage =
                        'El celular debe tener entre 7 y 15 números.',
                  );
                  return;
                }
                Navigator.pop(context, true);
              },
              icon: const Icon(Icons.save_outlined),
              label: const Text('Guardar'),
            ),
          ],
        ),
      ),
    );
    if (save == true && name.text.trim().isNotEmpty) {
      await _store.save(
        WorkshopMechanic(
          id:
              current?.id ??
              '${widget.workshopId}-${DateTime.now().microsecondsSinceEpoch}',
          workshopId: widget.workshopId,
          name: name.text.trim(),
          specialty: specialty.text.trim().isEmpty
              ? 'Mecánica general'
              : specialty.text.trim(),
          phone: phone.text.trim(),
          bio: bio.text.trim(),
          experienceYears: int.tryParse(experience.text.trim()) ?? 0,
          photoBytes: photoBytes,
          available: current?.available ?? true,
          active: true,
        ),
      );
    }
    name.dispose();
    specialty.dispose();
    phone.dispose();
    bio.dispose();
    experience.dispose();
  }
}

class _WorkshopChatPanel extends StatelessWidget {
  const _WorkshopChatPanel({
    required this.workshopId,
    required this.brand,
    this.initialConversationId,
    this.onInitialConversationOpened,
  });

  final String workshopId;
  final WorkshopBrand brand;
  final String? initialConversationId;
  final VoidCallback? onInitialConversationOpened;

  @override
  Widget build(BuildContext context) {
    final conversationId = initialConversationId?.trim() ?? '';
    if (conversationId.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        onInitialConversationOpened?.call();
        _openInitialConversation(context, conversationId);
      });
    }
    return Align(
      alignment: Alignment.topLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: const Color(0xE8191B1F),
            border: Border.all(color: brand.accentColor.withValues(alpha: .45)),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.forum_outlined, color: brand.accentColor),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Chat con clientes',
                          style: TextStyle(
                            fontSize: 19,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                        Text(
                          'Solo aparecen conversaciones iniciadas con este taller.',
                          style: TextStyle(
                            color: Color(0xFFBFC2C7),
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Chip(
                    avatar: const Icon(Icons.lock_outline_rounded, size: 16),
                    label: const Text('Privado por taller'),
                    side: BorderSide(
                      color: brand.accentColor.withValues(alpha: .5),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              if (!ApiClient.cloudEnabled)
                ValueListenableBuilder<int>(
                  valueListenable: LocalChatStore.revision,
                  builder: (context, _, _) =>
                      FutureBuilder<List<LocalChatConversation>>(
                        future: LocalChatStore().listConversations(workshopId),
                        builder: (context, snapshot) {
                          if (!snapshot.hasData) {
                            return LinearProgressIndicator(
                              color: brand.accentColor,
                            );
                          }
                          final conversations = snapshot.data!;
                          if (conversations.isEmpty) {
                            return const Text(
                              'Todavía no hay conversaciones con clientes.',
                              style: TextStyle(color: Color(0xFFBFC2C7)),
                            );
                          }
                          return Wrap(
                            spacing: 10,
                            runSpacing: 10,
                            children: [
                              for (final conversation in conversations)
                                SizedBox(
                                  width: 320,
                                  child: ListTile(
                                    tileColor: const Color(0xFF22252A),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(10),
                                      side: const BorderSide(
                                        color: Color(0xFF3A3E45),
                                      ),
                                    ),
                                    leading: CircleAvatar(
                                      backgroundColor: brand.accentColor
                                          .withValues(alpha: .15),
                                      foregroundColor: brand.accentColor,
                                      child: Text(
                                        conversation.clientName.trim().isEmpty
                                            ? 'C'
                                            : conversation.clientName
                                                  .trim()[0]
                                                  .toUpperCase(),
                                      ),
                                    ),
                                    title: Text(
                                      conversation.clientName,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                    subtitle: Text(
                                      conversation.lastMessage,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    trailing: const Icon(
                                      Icons.chevron_right_rounded,
                                    ),
                                    onTap: () => _openLocalConversation(
                                      context,
                                      conversation,
                                    ),
                                  ),
                                ),
                            ],
                          );
                        },
                      ),
                ),
              if (ApiClient.cloudEnabled) ...[
                const SizedBox(height: 18),
                const Divider(),
                const SizedBox(height: 8),
                StreamBuilder<List<Map<String, dynamic>>>(
                  stream: ChatRepository().watchWorkshopConversations(
                    workshopId,
                  ),
                  builder: (context, snapshot) {
                    if (snapshot.hasError) {
                      return const Text(
                        'No fue posible cargar los mensajes en este momento.',
                        style: TextStyle(color: Color(0xFFFF8589)),
                      );
                    }
                    if (!snapshot.hasData) {
                      return LinearProgressIndicator(color: brand.accentColor);
                    }
                    final conversations = snapshot.data!;
                    if (conversations.isEmpty) {
                      return const Text(
                        'Todavía no hay conversaciones con clientes.',
                        style: TextStyle(color: Color(0xFFBFC2C7)),
                      );
                    }
                    return FutureBuilder<List<WorkshopChatPreview>>(
                      future: ChatRepository().workshopPreviews(
                        workshopId: workshopId,
                        conversations: conversations,
                      ),
                      builder: (context, previewSnapshot) {
                        if (previewSnapshot.hasError) {
                          return const Text(
                            'No fue posible cargar los datos de las conversaciones.',
                            style: TextStyle(color: Color(0xFFFF8589)),
                          );
                        }
                        if (!previewSnapshot.hasData) {
                          return LinearProgressIndicator(
                            color: brand.accentColor,
                          );
                        }
                        final previews = previewSnapshot.data!;
                        return Container(
                          decoration: BoxDecoration(
                            color: const Color(0xFF171A1E),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: const Color(0xFF343941)),
                          ),
                          child: ListView.separated(
                            shrinkWrap: true,
                            physics: const NeverScrollableScrollPhysics(),
                            itemCount: previews.length,
                            separatorBuilder: (_, __) =>
                                const Divider(height: 1),
                            itemBuilder: (context, index) =>
                                _CloudConversationTile(
                                  preview: previews[index],
                                  accent: brand.accentColor,
                                  onTap: () => _openConversation(
                                    context,
                                    previews[index].conversationId,
                                    clientName: previews[index].clientName,
                                    avatarUrl: previews[index].avatarUrl,
                                  ),
                                ),
                          ),
                        );
                      },
                    );
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openInitialConversation(
    BuildContext context,
    String conversationId,
  ) async {
    final repository = ChatRepository();
    var clientName = 'Cliente';
    String? avatarUrl;
    try {
      final preview = await repository.workshopPreviewForConversation(
        conversationId,
      );
      if (preview != null) {
        clientName = preview.clientName;
        avatarUrl = preview.avatarUrl;
      }
    } catch (_) {
      // Si una conexión se interrumpe, el chat sigue abriendo; la cabecera
      // usará “Cliente” únicamente como respaldo temporal.
    }
    if (!context.mounted) return;
    await _openConversation(
      context,
      conversationId,
      clientName: clientName,
      avatarUrl: avatarUrl,
    );
  }

  Future<void> _openLocalConversation(
    BuildContext context,
    LocalChatConversation conversation,
  ) async {
    final controller = TextEditingController();
    final store = LocalChatStore();
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Text('Conversación con ${conversation.clientName}'),
        content: SizedBox(
          width: 480,
          height: 460,
          child: Column(
            children: [
              Expanded(
                child: ValueListenableBuilder<int>(
                  valueListenable: LocalChatStore.revision,
                  builder: (context, _, _) =>
                      FutureBuilder<List<LocalChatMessage>>(
                        future: store.listMessages(
                          workshopId: workshopId,
                          clientEmail: conversation.clientEmail,
                        ),
                        builder: (context, snapshot) {
                          final messages = snapshot.data ?? const [];
                          if (!snapshot.hasData) {
                            return Center(
                              child: CircularProgressIndicator(
                                color: brand.accentColor,
                              ),
                            );
                          }
                          return ListView.builder(
                            itemCount: messages.length,
                            itemBuilder: (context, index) {
                              final message = messages[index];
                              final mine = message.sentByWorkshop;
                              return Align(
                                alignment: mine
                                    ? Alignment.centerRight
                                    : Alignment.centerLeft,
                                child: Container(
                                  constraints: const BoxConstraints(
                                    maxWidth: 390,
                                  ),
                                  margin: const EdgeInsets.only(bottom: 8),
                                  padding: const EdgeInsets.all(11),
                                  decoration: BoxDecoration(
                                    color: mine
                                        ? brand.accentColor
                                        : const Color(0xFF292C31),
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: Text(
                                    message.body,
                                    style: TextStyle(
                                      color: mine ? Colors.black : Colors.white,
                                    ),
                                  ),
                                ),
                              );
                            },
                          );
                        },
                      ),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: controller,
                      onSubmitted: (_) =>
                          _sendLocalReply(store, conversation, controller),
                      decoration: const InputDecoration(
                        hintText: 'Escribe una respuesta...',
                        prefixIcon: Icon(Icons.chat_bubble_outline_rounded),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filled(
                    tooltip: 'Enviar',
                    onPressed: () =>
                        _sendLocalReply(store, conversation, controller),
                    icon: const Icon(Icons.send_rounded),
                  ),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cerrar'),
          ),
        ],
      ),
    );
    controller.dispose();
  }

  Future<void> _sendLocalReply(
    LocalChatStore store,
    LocalChatConversation conversation,
    TextEditingController controller,
  ) async {
    final text = controller.text.trim();
    if (text.isEmpty) return;
    controller.clear();
    await store.sendWorkshopMessage(
      workshopId: workshopId,
      workshopName: brand.name,
      clientName: conversation.clientName,
      clientEmail: conversation.clientEmail,
      body: text,
    );
  }

  Future<void> _openConversation(
    BuildContext context,
    String conversationId, {
    String clientName = 'Cliente',
    String? avatarUrl,
  }) async {
    final repository = ChatRepository();
    await repository.markConversationRead(conversationId);
    if (!context.mounted) return;
    final controller = TextEditingController();
    final messageScrollController = ScrollController();
    void scrollMessagesToBottom() {
      void scrollNow() {
        if (!messageScrollController.hasClients) return;
        messageScrollController.jumpTo(
          messageScrollController.position.maxScrollExtent,
        );
      }

      WidgetsBinding.instance.addPostFrameCallback((_) {
        scrollNow();
        // Un segundo ajuste cubre los casos en que un mensaje, una imagen o
        // una barra de texto multilínea terminan de cambiar su altura.
        Future<void>.delayed(const Duration(milliseconds: 120), scrollNow);
      });
    }

    final selectedMessage = ValueNotifier<Map<String, dynamic>?>(null);
    // Realtime confirma el cambio para todos los equipos. Esta lista evita
    // que el administrador siga viendo unos segundos su propio mensaje luego
    // de retirarlo, mientras llega la confirmación desde la nube.
    final deletedMessageIds = ValueNotifier<Set<String>>(<String>{});
    final media = MediaQuery.sizeOf(context);
    final mobile = media.width < 600;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => ValueListenableBuilder<Map<String, dynamic>?>(
        valueListenable: selectedMessage,
        builder: (context, selected, _) => AlertDialog(
          insetPadding: mobile ? EdgeInsets.zero : const EdgeInsets.all(24),
          titlePadding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
          contentPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          title: selected == null
              ? Row(
                  children: [
                    IconButton(
                      tooltip: 'Volver al panel del taller',
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.arrow_back_rounded),
                    ),
                    CircleAvatar(
                      radius: 20,
                      backgroundColor: brand.accentColor.withValues(alpha: .18),
                      foregroundImage: avatarUrl == null || avatarUrl.isEmpty
                          ? null
                          : NetworkImage(avatarUrl),
                      child: avatarUrl == null || avatarUrl.isEmpty
                          ? Text(
                              clientName.trim().isEmpty
                                  ? 'C'
                                  : clientName
                                        .trim()
                                        .characters
                                        .first
                                        .toUpperCase(),
                              style: TextStyle(
                                color: brand.accentColor,
                                fontWeight: FontWeight.w900,
                              ),
                            )
                          : null,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            clientName.trim().isEmpty ? 'Cliente' : clientName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 18),
                          ),
                          const Text(
                            'Conversación privada',
                            style: TextStyle(
                              color: Color(0xFFBFC2C7),
                              fontSize: 11,
                              fontWeight: FontWeight.normal,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                )
              : Row(
                  children: [
                    IconButton(
                      tooltip: 'Cancelar selección',
                      onPressed: () => selectedMessage.value = null,
                      icon: const Icon(Icons.close_rounded),
                    ),
                    const Spacer(),
                    IconButton(
                      tooltip: 'Copiar mensaje',
                      onPressed: () async {
                        final text = selected['body']?.toString().trim() ?? '';
                        if (text.isNotEmpty) {
                          await Clipboard.setData(ClipboardData(text: text));
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('Mensaje copiado.')),
                            );
                          }
                        }
                        selectedMessage.value = null;
                      },
                      icon: const Icon(Icons.copy_outlined),
                    ),
                    if ((selected['attachment_path']?.toString() ?? '')
                        .isNotEmpty)
                      IconButton(
                        tooltip: 'Descargar adjunto',
                        onPressed: () async {
                          final path = selected['attachment_path'].toString();
                          final url = await repository.signedAttachmentUrl(
                            path,
                          );
                          if (context.mounted) {
                            await ChatAttachmentActions.download(
                              context,
                              url: url,
                              fileName: path
                                  .split('/')
                                  .last
                                  .replaceFirst(RegExp(r'^\\d+_'), ''),
                            );
                          }
                          selectedMessage.value = null;
                        },
                        icon: const Icon(Icons.download_outlined),
                      ),
                    if (selected['sender_id'] == repository.currentUserId)
                      IconButton(
                        tooltip: 'Eliminar mensaje',
                        color: Colors.redAccent,
                        onPressed: () async {
                          final confirmed = await showDialog<bool>(
                            context: context,
                            builder: (confirmContext) => AlertDialog(
                              title: const Text('¿Eliminar mensaje?'),
                              content: const Text(
                                'Se eliminará para ambas personas del chat.',
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () =>
                                      Navigator.pop(confirmContext, false),
                                  child: const Text('Cancelar'),
                                ),
                                FilledButton.icon(
                                  onPressed: () =>
                                      Navigator.pop(confirmContext, true),
                                  icon: const Icon(
                                    Icons.delete_outline_rounded,
                                  ),
                                  label: const Text('Eliminar'),
                                ),
                              ],
                            ),
                          );
                          if (confirmed == true) {
                            await repository.deleteOwnMessage(
                              messageId: selected['id'].toString(),
                              attachmentPath: selected['attachment_path']
                                  ?.toString(),
                            );
                            deletedMessageIds.value = {
                              ...deletedMessageIds.value,
                              selected['id'].toString(),
                            };
                          }
                          selectedMessage.value = null;
                        },
                        icon: const Icon(Icons.delete_outline_rounded),
                      ),
                  ],
                ),
          content: SizedBox(
            width: mobile ? media.width : 480,
            height: mobile ? media.height - 82 : 460,
            child: Column(
              children: [
                Expanded(
                  child: StreamBuilder<List<Map<String, dynamic>>>(
                    stream: repository.watchMessages(conversationId),
                    builder: (context, snapshot) {
                      final messages = (snapshot.data ?? const [])
                          .where(
                            (message) => !deletedMessageIds.value.contains(
                              message['id']?.toString(),
                            ),
                          )
                          .toList(growable: false);
                      if (!snapshot.hasData) {
                        return Center(
                          child: CircularProgressIndicator(
                            color: brand.accentColor,
                          ),
                        );
                      }
                      scrollMessagesToBottom();
                      return ListView.builder(
                        controller: messageScrollController,
                        padding: const EdgeInsets.only(bottom: 88),
                        itemCount: messages.length + 1,
                        itemBuilder: (context, index) {
                          if (index == 0) {
                            return _ChatWelcomeBanner(
                              workshopName: brand.name,
                              accent: brand.accentColor,
                            );
                          }
                          final message = messages[index - 1];
                          final mine =
                              message['sender_id'] == repository.currentUserId;
                          return Align(
                            alignment: mine
                                ? Alignment.centerRight
                                : Alignment.centerLeft,
                            child: Container(
                              constraints: const BoxConstraints(maxWidth: 390),
                              margin: const EdgeInsets.only(bottom: 8),
                              padding: const EdgeInsets.all(11),
                              decoration: BoxDecoration(
                                color: mine
                                    ? brand.accentColor
                                    : const Color(0xFF292C31),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: _AdminCloudMessage(
                                message: message,
                                repository: repository,
                                own: mine,
                                onLongPress: () =>
                                    selectedMessage.value = message,
                              ),
                            ),
                          );
                        },
                      );
                    },
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    IconButton(
                      tooltip: 'Adjuntar foto o archivo',
                      onPressed: () => _showAdminAttachmentMenu(
                        context,
                        brand.accentColor,
                        repository,
                        conversationId,
                      ),
                      icon: Icon(
                        Icons.add_photo_alternate_outlined,
                        color: brand.accentColor,
                      ),
                    ),
                    Expanded(
                      child: TextField(
                        controller: controller,
                        onChanged: (_) => scrollMessagesToBottom(),
                        minLines: 1,
                        maxLines: 10,
                        keyboardType: TextInputType.multiline,
                        textInputAction: TextInputAction.send,
                        onSubmitted: (_) async {
                          final text = controller.text.trim();
                          if (text.isEmpty) return;
                          await repository.sendMessage(
                            conversationId: conversationId,
                            body: text,
                          );
                          controller.clear();
                        },
                        decoration: InputDecoration(
                          hintText: 'Escribe una respuesta...',
                          isDense: true,
                          filled: true,
                          fillColor: const Color(0xFF20262C),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 12,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(25),
                            borderSide: const BorderSide(
                              color: Color(0xFF414850),
                            ),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(25),
                            borderSide: const BorderSide(
                              color: Color(0xFFDEE2E6),
                            ),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(25),
                            borderSide: BorderSide(
                              color: brand.accentColor,
                              width: 2,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filled(
                      tooltip: 'Enviar',
                      onPressed: () async {
                        final text = controller.text.trim();
                        if (text.isEmpty) return;
                        await repository.sendMessage(
                          conversationId: conversationId,
                          body: text,
                        );
                        controller.clear();
                      },
                      icon: const Icon(Icons.send_rounded),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    controller.dispose();
    messageScrollController.dispose();
    selectedMessage.dispose();
    deletedMessageIds.dispose();
  }
}

class _CloudConversationTile extends StatelessWidget {
  const _CloudConversationTile({
    required this.preview,
    required this.accent,
    required this.onTap,
  });

  final WorkshopChatPreview preview;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final name = preview.clientName.trim();
    final stamp = preview.updatedAt;
    final time = stamp == null
        ? ''
        : '${stamp.day.toString().padLeft(2, '0')}/${stamp.month.toString().padLeft(2, '0')} ${stamp.hour.toString().padLeft(2, '0')}:${stamp.minute.toString().padLeft(2, '0')}';
    return ListTile(
      minVerticalPadding: 12,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      onTap: onTap,
      leading: CircleAvatar(
        radius: 26,
        backgroundColor: accent.withValues(alpha: .18),
        foregroundImage: preview.avatarUrl == null
            ? null
            : NetworkImage(preview.avatarUrl!),
        child: preview.avatarUrl == null
            ? Text(
                name.isEmpty ? 'C' : name.characters.first.toUpperCase(),
                style: TextStyle(
                  color: accent,
                  fontWeight: FontWeight.w900,
                  fontSize: 18,
                ),
              )
            : null,
      ),
      title: Text(
        name.isEmpty ? 'Cliente' : name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w800),
      ),
      subtitle: Text(
        preview.lastMessage,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: Color(0xFFBFC2C7)),
      ),
      trailing: SizedBox(
        width: 62,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (time.isNotEmpty)
              Text(
                time,
                style: const TextStyle(fontSize: 11, color: Color(0xFFBFC2C7)),
              ),
            const SizedBox(height: 5),
            if (preview.unreadCount > 0)
              Container(
                constraints: const BoxConstraints(minWidth: 21, minHeight: 21),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: accent,
                  shape: BoxShape.circle,
                ),
                alignment: Alignment.center,
                child: Text(
                  preview.unreadCount > 99 ? '99+' : '${preview.unreadCount}',
                  style: const TextStyle(
                    color: Colors.black,
                    fontSize: 11,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

Future<void> _showAdminAttachmentMenu(
  BuildContext context,
  Color accent,
  ChatRepository repository,
  String conversationId,
) async {
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: const Color(0xFF1A1F24),
    builder: (sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: Icon(Icons.photo_camera_outlined, color: accent),
            title: const Text('Tomar foto'),
            onTap: () {
              Navigator.pop(sheetContext);
              _sendAdminCameraPhoto(repository, conversationId);
            },
          ),
          ListTile(
            leading: Icon(Icons.photo_library_outlined, color: accent),
            title: const Text('Elegir de galería'),
            onTap: () {
              Navigator.pop(sheetContext);
              _sendAdminPickedFile(repository, conversationId, imageOnly: true);
            },
          ),
          ListTile(
            leading: Icon(Icons.description_outlined, color: accent),
            title: const Text('Enviar documento'),
            onTap: () {
              Navigator.pop(sheetContext);
              _sendAdminPickedFile(
                repository,
                conversationId,
                imageOnly: false,
              );
            },
          ),
        ],
      ),
    ),
  );
}

Future<void> _sendAdminCameraPhoto(
  ChatRepository repository,
  String conversationId,
) async {
  final photo = await ImagePicker().pickImage(
    source: ImageSource.camera,
    imageQuality: 85,
  );
  if (photo == null) return;
  await repository.sendAttachment(
    conversationId: conversationId,
    bytes: await photo.readAsBytes(),
    fileName: 'foto-${DateTime.now().millisecondsSinceEpoch}.jpg',
    mimeType: 'image/jpeg',
  );
}

Future<void> _sendAdminPickedFile(
  ChatRepository repository,
  String conversationId, {
  required bool imageOnly,
}) async {
  final picked = await FilePicker.platform.pickFiles(
    type: imageOnly ? FileType.image : FileType.custom,
    allowedExtensions: imageOnly ? null : const ['pdf', 'doc', 'docx'],
    withData: true,
  );
  final file = picked?.files.single;
  final bytes = file?.bytes;
  if (file == null || bytes == null) return;
  await repository.sendAttachment(
    conversationId: conversationId,
    bytes: bytes,
    fileName: file.name,
    mimeType: _adminMimeType(file.name, image: imageOnly),
  );
}

String _adminMimeType(String fileName, {required bool image}) {
  final lower = fileName.toLowerCase();
  if (lower.endsWith('.pdf')) return 'application/pdf';
  if (lower.endsWith('.doc')) return 'application/msword';
  if (lower.endsWith('.docx')) {
    return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
  }
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.webp')) return 'image/webp';
  if (lower.endsWith('.gif')) return 'image/gif';
  return 'image/jpeg';
}

class _AdminCloudMessage extends StatelessWidget {
  const _AdminCloudMessage({
    required this.message,
    required this.repository,
    required this.own,
    this.onLongPress,
  });

  final Map<String, dynamic> message;
  final ChatRepository repository;
  final bool own;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final body = message['body']?.toString().trim() ?? '';
    final path = message['attachment_path']?.toString() ?? '';
    final fileName = path.split('/').last.replaceFirst(RegExp(r'^\d+_'), '');
    final isImage = RegExp(
      r'\.(jpe?g|png|webp|gif)$',
      caseSensitive: false,
    ).hasMatch(fileName);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onLongPress: onLongPress,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (path.isNotEmpty)
            FutureBuilder<String>(
              future: repository.signedAttachmentUrl(path),
              builder: (context, snapshot) {
                if (!snapshot.hasData) {
                  return const SizedBox(
                    width: 220,
                    height: 110,
                    child: Center(child: CircularProgressIndicator()),
                  );
                }
                final url = snapshot.data!;
                return InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => isImage
                      ? ChatAttachmentActions.openImage(
                          context,
                          url: url,
                          fileName: fileName,
                          onDelete: own
                              ? (viewerContext) =>
                                    _deleteOwnAttachment(viewerContext, context)
                              : null,
                        )
                      : ChatAttachmentActions.download(
                          context,
                          url: url,
                          fileName: fileName,
                        ),
                  child: isImage
                      ? ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: Image.network(
                            url,
                            width: 220,
                            height: 130,
                            fit: BoxFit.cover,
                          ),
                        )
                      : Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.download_for_offline_outlined),
                            const SizedBox(width: 8),
                            Flexible(child: Text(fileName)),
                            if (own)
                              IconButton(
                                tooltip: 'Eliminar archivo',
                                color: Colors.redAccent,
                                onPressed: () =>
                                    _deleteOwnAttachment(context, context),
                                icon: const Icon(Icons.delete_outline_rounded),
                              ),
                          ],
                        ),
                );
              },
            ),
          if (body.isNotEmpty) ...[
            if (path.isNotEmpty) const SizedBox(height: 8),
            Text(
              body,
              style: TextStyle(color: own ? Colors.black : Colors.white),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _deleteOwnAttachment(
    BuildContext viewerContext,
    BuildContext chatContext,
  ) async {
    final confirmed = await showDialog<bool>(
      context: viewerContext,
      builder: (context) => AlertDialog(
        title: const Text('¿Eliminar archivo?'),
        content: const Text(
          'Se eliminará este archivo y su mensaje para ambas personas.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancelar'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.delete_outline_rounded),
            label: const Text('Eliminar'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await repository.deleteOwnMessage(
        messageId: message['id'].toString(),
        attachmentPath: message['attachment_path']?.toString(),
      );
      if (viewerContext.mounted) Navigator.pop(viewerContext);
    } catch (_) {
      if (chatContext.mounted) {
        ScaffoldMessenger.of(chatContext).showSnackBar(
          const SnackBar(content: Text('No fue posible eliminar el archivo.')),
        );
      }
    }
  }
}

class _ChatWelcomeBanner extends StatelessWidget {
  const _ChatWelcomeBanner({required this.workshopName, required this.accent});

  final String workshopName;
  final Color accent;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    margin: const EdgeInsets.only(bottom: 12),
    padding: const EdgeInsets.all(11),
    decoration: BoxDecoration(
      color: accent.withValues(alpha: .12),
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: accent.withValues(alpha: .42)),
    ),
    child: Text(
      '¡Hola! Bienvenido a $workshopName. ¿En qué podemos ayudarte?',
      textAlign: TextAlign.center,
      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
    ),
  );
}

class _WorkshopClientsPanel extends StatefulWidget {
  const _WorkshopClientsPanel({required this.workshopId, required this.brand});

  final String workshopId;
  final WorkshopBrand brand;

  @override
  State<_WorkshopClientsPanel> createState() => _WorkshopClientsPanelState();
}

class _WorkshopClientsPanelState extends State<_WorkshopClientsPanel> {
  final _service = WorkshopClientsService();
  final _chatStore = LocalChatStore();
  late Future<List<WorkshopClientRecord>> _future;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _future = _load();
    _timer = Timer.periodic(const Duration(seconds: 20), (_) => _refresh());
  }

  @override
  void didUpdateWidget(covariant _WorkshopClientsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.workshopId != widget.workshopId) _refresh();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<List<WorkshopClientRecord>> _load() async {
    if (widget.workshopId.isEmpty) return const [];
    return _service.list(widget.workshopId);
  }

  void _refresh() {
    if (!mounted) return;
    setState(() => _future = _load());
  }

  @override
  Widget build(BuildContext context) =>
      FutureBuilder<List<WorkshopClientRecord>>(
        future: _future,
        builder: (context, snapshot) {
          final clients = snapshot.data ?? const <WorkshopClientRecord>[];
          if (snapshot.connectionState == ConnectionState.waiting &&
              !snapshot.hasData) {
            return Center(
              child: CircularProgressIndicator(color: widget.brand.accentColor),
            );
          }
          if (snapshot.hasError) {
            return const Center(
              child: Text(
                'No fue posible consultar tus clientes.',
                style: TextStyle(color: Color(0xFFFF9A9A)),
              ),
            );
          }
          if (clients.isEmpty) {
            return const Center(
              child: Text(
                'Aún no tienes clientes en tu lista.',
                style: TextStyle(color: Color(0xFFBFC2C7)),
              ),
            );
          }
          return Column(
            children: [
              for (var index = 0; index < clients.length; index++) ...[
                _WorkshopClientRow(
                  client: clients[index],
                  accent: widget.brand.accentColor,
                  onOpenChat: () => _openClientChat(clients[index]),
                  onRemove: () => _removeClient(clients[index]),
                ),
                if (index < clients.length - 1)
                  const Divider(height: 1, color: Color(0xFF30343A)),
              ],
            ],
          );
        },
      );

  Future<void> _openClientChat(WorkshopClientRecord client) async {
    if (!ApiClient.cloudEnabled) {
      await _openLocalClientChat(client);
      return;
    }
    try {
      final repository = ChatRepository();
      final conversationId = await repository.openWorkshopConversation(
        workshopId: widget.workshopId,
        clientId: client.userId,
      );
      if (!mounted) return;
      await _openCloudClientChat(client, repository, conversationId);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'No se pudo abrir el historial en la nube. Inténtalo nuevamente.',
          ),
        ),
      );
    }
  }

  Widget _clientChatTitle(WorkshopClientRecord client) {
    final initial = client.fullName.trim().isEmpty
        ? 'C'
        : client.fullName.trim()[0].toUpperCase();
    final hasAvatar = client.avatarUrl?.trim().isNotEmpty ?? false;
    return Row(
      children: [
        CircleAvatar(
          radius: 18,
          backgroundColor: widget.brand.accentColor.withValues(alpha: .16),
          backgroundImage: hasAvatar ? NetworkImage(client.avatarUrl!) : null,
          child: hasAvatar
              ? null
              : Text(
                  initial,
                  style: TextStyle(
                    color: widget.brand.accentColor,
                    fontWeight: FontWeight.w900,
                  ),
                ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            client.fullName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }

  Future<void> _openLocalClientChat(WorkshopClientRecord client) async {
    final controller = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: _clientChatTitle(client),
        content: SizedBox(
          width: 560,
          height: 520,
          child: Column(
            children: [
              Expanded(
                child: ValueListenableBuilder<int>(
                  valueListenable: LocalChatStore.revision,
                  builder: (_, _, _) => FutureBuilder<List<LocalChatMessage>>(
                    future: _chatStore.listMessages(
                      workshopId: widget.workshopId,
                      clientEmail: client.email,
                    ),
                    builder: (context, snapshot) {
                      final messages =
                          snapshot.data ?? const <LocalChatMessage>[];
                      if (!snapshot.hasData) {
                        return Center(
                          child: CircularProgressIndicator(
                            color: widget.brand.accentColor,
                          ),
                        );
                      }
                      if (messages.isEmpty) {
                        return const Center(
                          child: Text(
                            'Inicia la conversación con este cliente.',
                            style: TextStyle(color: Color(0xFFBFC2C7)),
                          ),
                        );
                      }
                      return ListView.builder(
                        itemCount: messages.length,
                        itemBuilder: (context, index) {
                          final message = messages[index];
                          final mine = message.sentByWorkshop;
                          return Align(
                            alignment: mine
                                ? Alignment.centerRight
                                : Alignment.centerLeft,
                            child: Container(
                              constraints: const BoxConstraints(maxWidth: 390),
                              margin: const EdgeInsets.only(bottom: 8),
                              padding: const EdgeInsets.all(11),
                              decoration: BoxDecoration(
                                color: mine
                                    ? widget.brand.accentColor
                                    : const Color(0xFF292C31),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Text(
                                message.body,
                                style: TextStyle(
                                  color: mine ? Colors.black : Colors.white,
                                ),
                              ),
                            ),
                          );
                        },
                      );
                    },
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: controller,
                      onSubmitted: (_) =>
                          _sendLocalClientMessage(client, controller),
                      decoration: const InputDecoration(
                        hintText: 'Escribe un mensaje...',
                        prefixIcon: Icon(Icons.chat_bubble_outline_rounded),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filled(
                    tooltip: 'Enviar',
                    onPressed: () =>
                        _sendLocalClientMessage(client, controller),
                    icon: const Icon(Icons.send_rounded),
                  ),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cerrar'),
          ),
        ],
      ),
    );
    controller.dispose();
  }

  Future<void> _sendLocalClientMessage(
    WorkshopClientRecord client,
    TextEditingController controller,
  ) async {
    final text = controller.text.trim();
    if (text.isEmpty) return;
    controller.clear();
    await _chatStore.sendWorkshopMessage(
      workshopId: widget.workshopId,
      workshopName: widget.brand.name,
      clientName: client.fullName,
      clientEmail: client.email,
      body: text,
    );
  }

  Future<void> _openCloudClientChat(
    WorkshopClientRecord client,
    ChatRepository repository,
    String conversationId,
  ) async {
    await repository.markConversationRead(conversationId);
    if (!mounted) return;
    final controller = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: _clientChatTitle(client),
        content: SizedBox(
          width: 560,
          height: 520,
          child: Column(
            children: [
              Expanded(
                child: StreamBuilder<List<Map<String, dynamic>>>(
                  stream: repository.watchMessages(conversationId),
                  builder: (context, snapshot) {
                    final messages = snapshot.data ?? const [];
                    if (!snapshot.hasData) {
                      return Center(
                        child: CircularProgressIndicator(
                          color: widget.brand.accentColor,
                        ),
                      );
                    }
                    if (messages.isEmpty) {
                      return const Center(
                        child: Text(
                          'Inicia la conversación con este cliente.',
                          style: TextStyle(color: Color(0xFFBFC2C7)),
                        ),
                      );
                    }
                    return ListView.builder(
                      itemCount: messages.length,
                      itemBuilder: (context, index) {
                        final message = messages[index];
                        final mine =
                            message['sender_id'] == repository.currentUserId;
                        return Align(
                          alignment: mine
                              ? Alignment.centerRight
                              : Alignment.centerLeft,
                          child: Container(
                            constraints: const BoxConstraints(maxWidth: 390),
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.all(11),
                            decoration: BoxDecoration(
                              color: mine
                                  ? widget.brand.accentColor
                                  : const Color(0xFF292C31),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: _cloudMessageBody(message, repository, mine),
                          ),
                        );
                      },
                    );
                  },
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  IconButton(
                    tooltip: 'Adjuntar foto o archivo',
                    onPressed: () =>
                        _showCloudAttachmentMenu(repository, conversationId),
                    icon: Icon(
                      Icons.add_photo_alternate_outlined,
                      color: widget.brand.accentColor,
                    ),
                  ),
                  Expanded(
                    child: TextField(
                      controller: controller,
                      onSubmitted: (_) async {
                        await _sendCloudClientMessage(
                          repository,
                          conversationId,
                          controller,
                        );
                      },
                      decoration: const InputDecoration(
                        hintText: 'Escribe un mensaje...',
                        prefixIcon: Icon(Icons.chat_bubble_outline_rounded),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filled(
                    tooltip: 'Enviar',
                    onPressed: () => _sendCloudClientMessage(
                      repository,
                      conversationId,
                      controller,
                    ),
                    icon: const Icon(Icons.send_rounded),
                  ),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cerrar'),
          ),
        ],
      ),
    );
    controller.dispose();
  }

  Future<void> _sendCloudClientMessage(
    ChatRepository repository,
    String conversationId,
    TextEditingController controller,
  ) async {
    final text = controller.text.trim();
    if (text.isEmpty) return;
    controller.clear();
    await repository.sendMessage(conversationId: conversationId, body: text);
  }

  Future<void> _showCloudAttachmentMenu(
    ChatRepository repository,
    String conversationId,
  ) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF1A1F24),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(
                Icons.photo_camera_outlined,
                color: widget.brand.accentColor,
              ),
              title: const Text('Tomar foto'),
              onTap: () {
                Navigator.pop(sheetContext);
                _takeCloudPhoto(repository, conversationId);
              },
            ),
            ListTile(
              leading: Icon(
                Icons.photo_library_outlined,
                color: widget.brand.accentColor,
              ),
              title: const Text('Elegir de galería'),
              onTap: () {
                Navigator.pop(sheetContext);
                _pickCloudAttachment(
                  repository,
                  conversationId,
                  imageOnly: true,
                );
              },
            ),
            ListTile(
              leading: Icon(
                Icons.description_outlined,
                color: widget.brand.accentColor,
              ),
              title: const Text('Enviar documento'),
              onTap: () {
                Navigator.pop(sheetContext);
                _pickCloudAttachment(
                  repository,
                  conversationId,
                  imageOnly: false,
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _takeCloudPhoto(
    ChatRepository repository,
    String conversationId,
  ) async {
    final photo = await ImagePicker().pickImage(
      source: ImageSource.camera,
      imageQuality: 85,
    );
    if (!mounted || photo == null) return;
    await repository.sendAttachment(
      conversationId: conversationId,
      bytes: await photo.readAsBytes(),
      fileName: 'foto-${DateTime.now().millisecondsSinceEpoch}.jpg',
      mimeType: 'image/jpeg',
    );
  }

  Future<void> _pickCloudAttachment(
    ChatRepository repository,
    String conversationId, {
    required bool imageOnly,
  }) async {
    final picked = await FilePicker.platform.pickFiles(
      type: imageOnly ? FileType.image : FileType.custom,
      allowedExtensions: imageOnly ? null : const ['pdf', 'doc', 'docx'],
      withData: true,
    );
    final file = picked?.files.single;
    final bytes = file?.bytes;
    if (!mounted || file == null || bytes == null) return;
    await repository.sendAttachment(
      conversationId: conversationId,
      bytes: bytes,
      fileName: file.name,
      mimeType: _adminMimeType(file.name, image: imageOnly),
    );
  }

  Widget _cloudMessageBody(
    Map<String, dynamic> message,
    ChatRepository repository,
    bool mine,
  ) {
    final body = message['body']?.toString().trim() ?? '';
    final path = message['attachment_path']?.toString() ?? '';
    final fileName = path.split('/').last.replaceFirst(RegExp(r'^\d+_'), '');
    final isImage = RegExp(
      r'\.(jpe?g|png|webp|gif)$',
      caseSensitive: false,
    ).hasMatch(fileName);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (path.isNotEmpty)
          isImage
              ? FutureBuilder<String>(
                  future: repository.signedAttachmentUrl(path),
                  builder: (_, snapshot) {
                    if (!snapshot.hasData) {
                      return const SizedBox(
                        width: 240,
                        height: 140,
                        child: Center(child: CircularProgressIndicator()),
                      );
                    }
                    return InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => ChatAttachmentActions.openImage(
                        context,
                        url: snapshot.data!,
                        fileName: fileName,
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Image.network(
                          snapshot.data!,
                          width: 240,
                          height: 140,
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) => const Padding(
                            padding: EdgeInsets.all(8),
                            child: Text('No fue posible cargar la imagen.'),
                          ),
                        ),
                      ),
                    );
                  },
                )
              : FutureBuilder<String>(
                  future: repository.signedAttachmentUrl(path),
                  builder: (context, snapshot) => InkWell(
                    onTap: snapshot.hasData
                        ? () => ChatAttachmentActions.download(
                            context,
                            url: snapshot.data!,
                            fileName: fileName,
                          )
                        : null,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.download_for_offline_outlined),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            fileName.isEmpty ? 'Archivo adjunto' : fileName,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
        if (mine && path.isNotEmpty)
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: () =>
                  _confirmDeleteCloudMessage(message, repository, path),
              icon: const Icon(Icons.delete_outline_rounded, size: 17),
              label: const Text('Eliminar archivo'),
              style: TextButton.styleFrom(foregroundColor: Colors.redAccent),
            ),
          ),
        if (body.isNotEmpty) ...[
          if (path.isNotEmpty) const SizedBox(height: 8),
          Text(
            body,
            style: TextStyle(color: mine ? Colors.black : Colors.white),
          ),
          if (mine)
            TextButton.icon(
              onPressed: () =>
                  _confirmDeleteCloudMessage(message, repository, null),
              icon: const Icon(Icons.delete_outline_rounded, size: 17),
              label: const Text('Eliminar mensaje'),
              style: TextButton.styleFrom(foregroundColor: Colors.redAccent),
            ),
        ],
      ],
    );
  }

  Future<void> _confirmDeleteCloudMessage(
    Map<String, dynamic> message,
    ChatRepository repository,
    String? attachmentPath,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('¿Eliminar mensaje?'),
        content: const Text('Se eliminará para ambas personas del chat.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancelar'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(dialogContext, true),
            icon: const Icon(Icons.delete_outline_rounded),
            label: const Text('Eliminar'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await repository.deleteOwnMessage(
        messageId: message['id'].toString(),
        attachmentPath: attachmentPath,
      );
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No fue posible eliminar el mensaje.')),
        );
      }
    }
  }

  Future<void> _removeClient(WorkshopClientRecord client) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Quitar cliente'),
        content: Text(
          '¿Quieres quitar a ${client.fullName} de tu lista de clientes? El historial del chat no se borrará.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancelar'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(dialogContext, true),
            icon: const Icon(Icons.person_remove_outlined),
            label: const Text('Quitar'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await _service.removeFromList(
        workshopId: widget.workshopId,
        clientId: client.userId,
      );
      if (!mounted) return;
      _refresh();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${client.fullName} fue retirado de la lista.')),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'No fue posible quitar al cliente. Intenta nuevamente.',
          ),
        ),
      );
    }
  }
}

class _WorkshopClientRow extends StatelessWidget {
  const _WorkshopClientRow({
    required this.client,
    required this.accent,
    required this.onOpenChat,
    required this.onRemove,
  });

  final WorkshopClientRecord client;
  final Color accent;
  final VoidCallback onOpenChat;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final initial = client.fullName.trim().isEmpty
        ? 'C'
        : client.fullName.trim()[0].toUpperCase();
    final phone = client.phone.trim().isEmpty
        ? 'Número de contacto no registrado'
        : client.phone.trim();
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
      leading: ClipOval(
        child: SizedBox.square(
          dimension: 46,
          child: client.avatarUrl == null
              ? ColoredBox(
                  color: accent.withValues(alpha: .16),
                  child: Center(
                    child: Text(
                      initial,
                      style: TextStyle(
                        color: accent,
                        fontWeight: FontWeight.w900,
                        fontSize: 18,
                      ),
                    ),
                  ),
                )
              : Image.network(
                  client.avatarUrl!,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => ColoredBox(
                    color: accent.withValues(alpha: .16),
                    child: Center(
                      child: Text(
                        initial,
                        style: TextStyle(
                          color: accent,
                          fontWeight: FontWeight.w900,
                          fontSize: 18,
                        ),
                      ),
                    ),
                  ),
                ),
        ),
      ),
      title: Text(
        client.fullName,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
      ),
      subtitle: Text(
        phone,
        style: const TextStyle(color: Color(0xFFBFC2C7), fontSize: 13),
      ),
      trailing: PopupMenuButton<String>(
        tooltip: 'Opciones del cliente',
        onSelected: (value) {
          if (value == 'chat') onOpenChat();
          if (value == 'remove') onRemove();
        },
        itemBuilder: (context) => const [
          PopupMenuItem(
            value: 'chat',
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.chat_bubble_outline_rounded),
              title: Text('Enviar mensaje'),
            ),
          ),
          PopupMenuItem(
            value: 'remove',
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                Icons.person_remove_outlined,
                color: Colors.redAccent,
              ),
              title: Text('Quitar de la lista'),
            ),
          ),
        ],
      ),
      onTap: onOpenChat,
    );
  }
}

class _WorkshopFeedbackPanel extends StatelessWidget {
  const _WorkshopFeedbackPanel({required this.workshopId, required this.brand});

  final String workshopId;
  final WorkshopBrand brand;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(18),
    decoration: BoxDecoration(
      color: const Color(0xF21B1D21),
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: const Color(0xFF3D4148)),
    ),
    child: ValueListenableBuilder<int>(
      valueListenable: WorkshopFeedbackStore.revision,
      builder: (_, _, _) => FutureBuilder<List<WorkshopFeedback>>(
        future: WorkshopFeedbackStore().list(workshopId),
        builder: (context, snapshot) {
          final feedback = snapshot.data ?? const <WorkshopFeedback>[];
          final average = feedback.isEmpty
              ? 0.0
              : feedback.fold<int>(0, (sum, item) => sum + item.rating) /
                    feedback.length;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.star_rounded, color: brand.accentColor),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text(
                      'Calificaciones del servicio',
                      style: TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  if (feedback.isNotEmpty)
                    Text(
                      '${average.toStringAsFixed(1)} / 5',
                      style: TextStyle(
                        color: brand.accentColor,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                feedback.isEmpty
                    ? 'Aún no has recibido valoraciones.'
                    : '${feedback.length} reporte(s) recibido(s)',
                style: const TextStyle(color: Color(0xFFBFC2C7)),
              ),
              if (feedback.isNotEmpty) ...[
                const SizedBox(height: 14),
                for (var index = 0; index < feedback.length; index++) ...[
                  _FeedbackRow(
                    feedback: feedback[index],
                    accent: brand.accentColor,
                  ),
                  if (index < feedback.length - 1)
                    const Divider(color: Color(0xFF34383E)),
                ],
              ],
            ],
          );
        },
      ),
    ),
  );
}

class _FeedbackRow extends StatelessWidget {
  const _FeedbackRow({required this.feedback, required this.accent});

  final WorkshopFeedback feedback;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final date = feedback.createdAt.toLocal();
    final formatted =
        '${date.day.toString().padLeft(2, '0')}/${date.month.toString().padLeft(2, '0')}/${date.year}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CircleAvatar(
            backgroundColor: accent.withValues(alpha: .16),
            foregroundColor: accent,
            child: Text('${feedback.rating}★'),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  feedback.clientName,
                  style: const TextStyle(fontWeight: FontWeight.w800),
                ),
                Text(
                  '${feedback.serviceType} · ${feedback.mechanicName}',
                  style: const TextStyle(
                    color: Color(0xFFC3C6CA),
                    fontSize: 12,
                  ),
                ),
                if (feedback.comment.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(feedback.comment),
                ],
                const SizedBox(height: 3),
                Text(
                  formatted,
                  style: const TextStyle(
                    color: Color(0xFF989DA4),
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _WorkshopCommercePanel extends StatefulWidget {
  const _WorkshopCommercePanel({
    required this.workshopId,
    required this.brand,
    this.catalogOnly = false,
    this.salesOnly = false,
  });
  final String workshopId;
  final WorkshopBrand brand;
  final bool catalogOnly;
  final bool salesOnly;

  @override
  State<_WorkshopCommercePanel> createState() => _WorkshopCommercePanelState();
}

class _WorkshopCommercePanelState extends State<_WorkshopCommercePanel> {
  final _store = CommerceStore();
  final _searchController = TextEditingController();
  final _searchFocusNode = FocusNode();
  List<CommerceProduct> _products = const [];
  List<CommerceOrder> _orders = const [];
  List<PointOfSaleTicket> _sales = const [];
  List<InventoryMovement> _movements = const [];
  bool _loading = true;
  String _query = '';
  String _category = 'Todos';
  int _section = 0;
  StreamSubscription<List<Map<String, dynamic>>>? _cloudSalesSubscription;
  StreamSubscription<List<Map<String, dynamic>>>? _cloudProductsSubscription;

  @override
  void initState() {
    super.initState();
    CommerceStore.revision.addListener(_load);
    if (ApiClient.cloudEnabled) {
      _cloudSalesSubscription = ApiClient().client
          .from('orders')
          .stream(primaryKey: ['id'])
          .eq('workshop_id', widget.workshopId)
          .listen((_) => _load());
      _cloudProductsSubscription = ApiClient().client
          .from('products')
          .stream(primaryKey: ['id'])
          .eq('workshop_id', widget.workshopId)
          .listen((_) => _load());
    }
    _load();
  }

  @override
  void dispose() {
    CommerceStore.revision.removeListener(_load);
    _cloudSalesSubscription?.cancel();
    _cloudProductsSubscription?.cancel();
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final products = await _store.listProducts(widget.workshopId);
    final orders = await _store.listOrders(workshopId: widget.workshopId);
    final sales = await _store.listPointOfSaleTickets(widget.workshopId);
    final movements = await _store.listInventoryMovements(widget.workshopId);
    if (!mounted) return;
    setState(() {
      _products = products;
      _orders = orders;
      _sales = sales;
      _movements = movements;
      _loading = false;
    });
  }

  List<CommerceProduct> get _filteredProducts {
    final query = _query.trim().toLowerCase();
    return _products.where((product) {
      final categoryMatches = switch (_category) {
        'Todos' => true,
        'Aceites y filtros' => {
          'Aceites y filtros',
          'Filtros',
          'Aceites',
        }.contains(product.category),
        _ => product.category == _category,
      };
      final value =
          '${product.name} ${product.brand} ${product.barcode} '
                  '${product.sku} ${product.category}'
              .toLowerCase();
      return categoryMatches && (query.isEmpty || value.contains(query));
    }).toList();
  }

  /// Muestra resultados accionables mientras se escribe. Así no es necesario
  /// buscar otra vez la tarjeta dentro del catálogo para abrir un repuesto.
  Widget _productSearchResults() {
    final query = _query.trim();
    if (query.isEmpty || _loading) return const SizedBox.shrink();

    final matches = _filteredProducts.take(6).toList();
    if (matches.isEmpty) return const SizedBox.shrink();

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF202328),
        border: Border.all(
          color: widget.brand.accentColor.withValues(alpha: .55),
        ),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(14, 11, 14, 5),
            child: Text(
              'Resultados: toca un repuesto para abrir su ficha',
              style: TextStyle(
                color: Color(0xFFBFC2C7),
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          for (var index = 0; index < matches.length; index++) ...[
            InkWell(
              borderRadius: BorderRadius.vertical(
                top: index == 0 ? const Radius.circular(12) : Radius.zero,
                bottom: index == matches.length - 1
                    ? const Radius.circular(12)
                    : Radius.zero,
              ),
              onTap: () => _openProductFromSearch(matches[index]),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 11,
                ),
                child: Row(
                  children: [
                    CircleAvatar(
                      radius: 17,
                      backgroundColor: widget.brand.accentColor.withValues(
                        alpha: .16,
                      ),
                      child: Icon(
                        _catalogIcon(matches[index].category),
                        color: widget.brand.accentColor,
                        size: 19,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            matches[index].name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w900),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            [
                              if (matches[index].brand.isNotEmpty)
                                matches[index].brand,
                              if (matches[index].sku.isNotEmpty)
                                'Ref. ${matches[index].sku}',
                              '${matches[index].stock} disponibles',
                            ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Color(0xFFBFC2C7),
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Icon(
                      Icons.chevron_right_rounded,
                      color: widget.brand.accentColor,
                    ),
                  ],
                ),
              ),
            ),
            if (index < matches.length - 1)
              const Divider(height: 1, color: Color(0xFF383C42)),
          ],
        ],
      ),
    );
  }

  void _openProductFromSearch(CommerceProduct product) {
    _searchController.value = TextEditingValue(
      text: product.name,
      selection: TextSelection.collapsed(offset: product.name.length),
    );
    setState(() => _query = product.name);
    _addProduct(product);
  }

  @override
  Widget build(BuildContext context) => widget.catalogOnly
      ? _partsCatalog()
      : widget.salesOnly
      ? _salesDashboard()
      : Container(
          width: double.infinity,
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: const Color(0xE8191B1F),
            border: Border.all(
              color: widget.brand.accentColor.withValues(alpha: .45),
            ),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LayoutBuilder(
                builder: (context, constraints) {
                  final compact = constraints.maxWidth < 720;
                  final heading = Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.storefront_outlined,
                        color: widget.brand.accentColor,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: const [
                            Text(
                              'Inventario y facturación',
                              style: TextStyle(
                                fontSize: 22,
                                fontWeight: FontWeight.w900,
                              ),
                            ),
                            SizedBox(height: 3),
                            Text(
                              'Controla existencias, pedidos y movimientos del taller.',
                              style: TextStyle(
                                color: Color(0xFFBFC2C7),
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  );
                  final addProduct = FilledButton.icon(
                    onPressed: () => _addProduct(),
                    icon: const Icon(Icons.add_rounded),
                    label: const Text('Registrar producto'),
                  );
                  if (compact) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        heading,
                        const SizedBox(height: 14),
                        Wrap(spacing: 8, runSpacing: 8, children: [addProduct]),
                      ],
                    );
                  }
                  return Row(
                    children: [
                      Expanded(child: heading),
                      addProduct,
                    ],
                  );
                },
              ),
              const SizedBox(height: 16),
              if (_loading)
                LinearProgressIndicator(color: widget.brand.accentColor)
              else ...[
                _inventorySummary(),
                const SizedBox(height: 14),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: SegmentedButton<int>(
                    segments: const [
                      ButtonSegment(
                        value: 0,
                        icon: Icon(Icons.inventory_2_outlined),
                        label: Text('Inventario'),
                      ),
                      ButtonSegment(
                        value: 1,
                        icon: Icon(Icons.shopping_bag_outlined),
                        label: Text('Pedidos web'),
                      ),
                      ButtonSegment(
                        value: 2,
                        icon: Icon(Icons.history_rounded),
                        label: Text('Movimientos'),
                      ),
                    ],
                    selected: {_section},
                    showSelectedIcon: false,
                    onSelectionChanged: (value) =>
                        setState(() => _section = value.first),
                  ),
                ),
                const SizedBox(height: 16),
                if (_section == 0) _inventorySection(),
                if (_section == 1) _onlineOrdersSection(),
                if (_section == 2) _movementsSection(),
              ],
            ],
          ),
        );

  Widget _partsCatalog() => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(22),
    decoration: BoxDecoration(
      color: const Color(0xF216181B),
      border: Border.all(
        color: widget.brand.accentColor.withValues(alpha: .42),
      ),
      borderRadius: BorderRadius.circular(22),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Catálogo de Repuestos',
                    style: TextStyle(fontSize: 28, fontWeight: FontWeight.w900),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${_products.length} ${_products.length == 1 ? 'repuesto' : 'repuestos'} en el catálogo',
                    style: const TextStyle(
                      color: Color(0xFF9CA2AA),
                      fontSize: 15,
                    ),
                  ),
                ],
              ),
            ),
            IconButton.filled(
              tooltip: 'Agregar repuesto',
              onPressed: () => _addProduct(),
              style: IconButton.styleFrom(
                backgroundColor: widget.brand.accentColor,
                foregroundColor: Colors.black,
                fixedSize: const Size(58, 58),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
              icon: const Icon(Icons.add_rounded, size: 34),
            ),
          ],
        ),
        const SizedBox(height: 22),
        LayoutBuilder(
          builder: (context, constraints) {
            final compact = constraints.maxWidth < 620;
            final search = TextField(
              controller: _searchController,
              focusNode: _searchFocusNode,
              onChanged: (value) => setState(() => _query = value),
              onSubmitted: _handleBarcodeSearch,
              decoration: InputDecoration(
                hintText: 'Buscar repuesto por nombre, marca o código...',
                prefixIcon: const Icon(Icons.search_rounded, size: 28),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        tooltip: 'Limpiar búsqueda',
                        onPressed: () {
                          _searchController.clear();
                          setState(() => _query = '');
                        },
                        icon: const Icon(Icons.close_rounded),
                      ),
                filled: true,
                fillColor: const Color(0xFF202328),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: const BorderSide(color: Color(0xFF3A3E45)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: const BorderSide(color: Color(0xFF3A3E45)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: BorderSide(
                    color: widget.brand.accentColor,
                    width: 1.5,
                  ),
                ),
              ),
            );
            final scanner = OutlinedButton.icon(
              onPressed: _focusBarcodeScanner,
              icon: const Icon(Icons.barcode_reader),
              label: const Text('Leer código'),
              style: OutlinedButton.styleFrom(
                minimumSize: Size(compact ? double.infinity : 150, 56),
                side: BorderSide(color: widget.brand.accentColor),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
            );
            return compact
                ? Column(
                    children: [
                      search,
                      const SizedBox(height: 10),
                      SizedBox(width: double.infinity, child: scanner),
                    ],
                  )
                : Row(
                    children: [
                      Expanded(child: search),
                      const SizedBox(width: 10),
                      scanner,
                    ],
                  );
          },
        ),
        _productSearchResults(),
        const SizedBox(height: 14),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final category in const [
                'Todos',
                'Motor',
                'Frenos',
                'Suspensión',
                'Eléctrico',
                'Llantas',
                'Accesorios',
                'Aceites y filtros',
                'Otros',
              ]) ...[
                ChoiceChip(
                  label: Text(category),
                  selected: _category == category,
                  selectedColor: widget.brand.accentColor,
                  checkmarkColor: Colors.black,
                  labelStyle: TextStyle(
                    color: _category == category ? Colors.black : Colors.white,
                    fontWeight: FontWeight.w800,
                  ),
                  side: const BorderSide(color: Color(0xFF44484F)),
                  onSelected: (_) => setState(() => _category = category),
                ),
                const SizedBox(width: 8),
              ],
            ],
          ),
        ),
        const SizedBox(height: 20),
        if (_loading)
          LinearProgressIndicator(color: widget.brand.accentColor)
        else if (_filteredProducts.isEmpty)
          _InventoryEmptyState(
            query: _query,
            accent: widget.brand.accentColor,
            onAdd: () => _addProduct(
              null,
              RegExp(r'^\d{6,}$').hasMatch(_query.trim()) ? _query.trim() : '',
            ),
          )
        else
          LayoutBuilder(
            builder: (context, constraints) {
              final columns = constraints.maxWidth >= 1080
                  ? 4
                  : constraints.maxWidth >= 760
                  ? 3
                  : constraints.maxWidth >= 480
                  ? 2
                  : 1;
              final width =
                  (constraints.maxWidth - ((columns - 1) * 12)) / columns;
              return Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  for (final product in _filteredProducts)
                    _catalogProductCard(product, width),
                ],
              );
            },
          ),
      ],
    ),
  );

  Widget _catalogProductCard(CommerceProduct product, double width) =>
      Container(
        width: width,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: const Color(0xFF1D1F22),
          border: Border.all(color: const Color(0xFF383C42)),
          borderRadius: BorderRadius.circular(18),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AspectRatio(
              // Igual que una tarjeta de catálogo moderna: foto cuadrada de
              // borde a borde, sin franjas ni márgenes alrededor.
              aspectRatio: 1,
              child: Container(
                color: const Color(0xFF101214),
                child: product.imageBytes != null
                    ? InkWell(
                        onTap: () => showProductGallery(
                          context,
                          photos: product.photos,
                          accent: widget.brand.accentColor,
                        ),
                        child: SizedBox.expand(
                          child: Image.memory(
                            product.imageBytes!,
                            fit: BoxFit.cover,
                            alignment: Alignment.center,
                            filterQuality: FilterQuality.high,
                          ),
                        ),
                      )
                    : Center(
                        child: Icon(
                          _catalogIcon(product.category),
                          color: widget.brand.accentColor,
                          size: 58,
                        ),
                      ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    product.category.toUpperCase(),
                    style: TextStyle(
                      color: widget.brand.accentColor,
                      fontSize: 11,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    product.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                  if (product.brand.isNotEmpty)
                    Text(
                      product.brand,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Color(0xFFA8ADB4)),
                    ),
                  const SizedBox(height: 8),
                  Text(
                    commerceMoney(product.priceCents),
                    style: TextStyle(
                      color: widget.brand.accentColor,
                      fontSize: 21,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color:
                          (product.stock > 0
                                  ? const Color(0xFF39D98A)
                                  : const Color(0xFFFF6B72))
                              .withValues(alpha: .14),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      product.stock > 0
                          ? '${product.stock} unidades disponibles'
                          : 'Agotado',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w900,
                        color: product.stock > 0
                            ? const Color(0xFF39D98A)
                            : const Color(0xFFFF6B72),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () => _addProduct(product),
                          icon: const Icon(Icons.edit_outlined, size: 18),
                          label: const Text('Editar'),
                        ),
                      ),
                      const SizedBox(width: 7),
                      IconButton.outlined(
                        tooltip: product.active
                            ? 'Ocultar a clientes'
                            : 'Publicar para clientes',
                        onPressed: () => _store.saveProduct(
                          product.copyWith(active: !product.active),
                        ),
                        color: product.active
                            ? const Color(0xFF39D98A)
                            : Colors.white54,
                        icon: Icon(
                          product.active
                              ? Icons.check_rounded
                              : Icons.visibility_off_outlined,
                        ),
                      ),
                      const SizedBox(width: 7),
                      IconButton.outlined(
                        tooltip: 'Eliminar',
                        onPressed: () => _deleteProduct(product),
                        color: const Color(0xFFFF6B72),
                        icon: const Icon(Icons.delete_outline_rounded),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      );

  IconData _catalogIcon(String category) => switch (category) {
    'Llantas' => Icons.tire_repair_outlined,
    'Frenos' => Icons.disc_full_outlined,
    'Eléctrico' => Icons.battery_charging_full_rounded,
    'Suspensión' => Icons.settings_input_component_outlined,
    'Accesorios' => Icons.sports_motorsports_outlined,
    'Aceites y filtros' || 'Filtros' => Icons.oil_barrel_outlined,
    _ => Icons.build_outlined,
  };

  Widget _inventorySummary() {
    final inventoryValue = _products.fold<int>(
      0,
      (total, product) => total + product.costPriceCents * product.stock,
    );
    final lowStock = _products.where((product) => product.lowStock).length;
    final units = _products.fold<int>(0, (total, item) => total + item.stock);
    return Wrap(
      spacing: 10,
      runSpacing: 10,
      children: [
        _CommerceSummaryChip(
          icon: Icons.category_outlined,
          label: '${_products.length} productos',
          color: widget.brand.accentColor,
        ),
        _CommerceSummaryChip(
          icon: Icons.layers_outlined,
          label: '$units unidades',
          color: const Color(0xFF4AA8FF),
        ),
        _CommerceSummaryChip(
          icon: Icons.warning_amber_rounded,
          label: '$lowStock con bajo stock',
          color: const Color(0xFFFFB020),
        ),
        _CommerceSummaryChip(
          icon: Icons.account_balance_wallet_outlined,
          label: 'Costo ${commerceMoney(inventoryValue)}',
          color: const Color(0xFF20C77A),
        ),
      ],
    );
  }

  Widget _inventorySection() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680),
        child: TextField(
          controller: _searchController,
          focusNode: _searchFocusNode,
          onChanged: (value) => setState(() => _query = value),
          onSubmitted: _handleBarcodeSearch,
          decoration: InputDecoration(
            hintText: 'Buscar por producto, marca, referencia o código...',
            prefixIcon: const Icon(Icons.search_rounded),
            suffixIcon: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_query.isNotEmpty)
                  IconButton(
                    tooltip: 'Limpiar búsqueda',
                    onPressed: () {
                      _searchController.clear();
                      setState(() => _query = '');
                    },
                    icon: const Icon(Icons.close_rounded),
                  ),
                IconButton(
                  tooltip: 'Leer con escáner USB o Bluetooth',
                  onPressed: _focusBarcodeScanner,
                  icon: const Icon(Icons.barcode_reader),
                ),
              ],
            ),
            filled: true,
            fillColor: const Color(0xFF23262B),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(16),
              borderSide: BorderSide.none,
            ),
          ),
        ),
      ),
      const SizedBox(height: 8),
      const Text(
        'El lector de códigos USB/Bluetooth escribe el código aquí y confirma con Enter.',
        style: TextStyle(color: Color(0xFF9399A1), fontSize: 11),
      ),
      _productSearchResults(),
      const SizedBox(height: 16),
      if (_filteredProducts.isEmpty)
        _InventoryEmptyState(
          query: _query,
          accent: widget.brand.accentColor,
          onAdd: () => _addProduct(
            null,
            RegExp(r'^\d{6,}$').hasMatch(_query.trim()) ? _query.trim() : '',
          ),
        )
      else
        LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth >= 1050
                ? (constraints.maxWidth - 36) / 4
                : constraints.maxWidth >= 720
                ? (constraints.maxWidth - 24) / 3
                : constraints.maxWidth >= 450
                ? (constraints.maxWidth - 12) / 2
                : constraints.maxWidth;
            return Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                for (final product in _filteredProducts)
                  _productCard(product, width),
              ],
            );
          },
        ),
    ],
  );

  Widget _productCard(CommerceProduct product, double width) {
    final photos = product.photos;
    return Container(
      width: width,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF22252A),
        border: Border.all(
          color: product.lowStock
              ? const Color(0xFFFFB020).withValues(alpha: .65)
              : const Color(0xFF3A3E45),
        ),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (photos.isNotEmpty) ...[
                InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () => showProductGallery(
                    context,
                    photos: photos,
                    accent: widget.brand.accentColor,
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Image.memory(
                      photos.first,
                      width: 54,
                      height: 54,
                      fit: BoxFit.cover,
                      filterQuality: FilterQuality.high,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Text(
                  product.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w900),
                ),
              ),
              PopupMenuButton<String>(
                onSelected: (value) {
                  if (value == 'edit') _addProduct(product);
                  if (value == 'delete') _deleteProduct(product);
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'edit', child: Text('Editar producto')),
                  PopupMenuItem(value: 'delete', child: Text('Eliminar')),
                ],
              ),
            ],
          ),
          if (product.brand.isNotEmpty)
            Text(
              product.brand,
              style: TextStyle(
                color: widget.brand.accentColor,
                fontWeight: FontWeight.w800,
                fontSize: 12,
              ),
            ),
          const SizedBox(height: 10),
          Text(
            commerceMoney(product.priceCents),
            style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w900),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Icon(
                Icons.inventory_2_outlined,
                size: 16,
                color: product.lowStock
                    ? const Color(0xFFFFB020)
                    : const Color(0xFF20C77A),
              ),
              const SizedBox(width: 6),
              Text(
                '${product.stock} disponibles',
                style: TextStyle(
                  color: product.lowStock
                      ? const Color(0xFFFFB020)
                      : const Color(0xFF20C77A),
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
          if (product.barcode.isNotEmpty) ...[
            const SizedBox(height: 7),
            Row(
              children: [
                const Icon(
                  Icons.barcode_reader,
                  size: 16,
                  color: Colors.white54,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    product.barcode,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white60,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
              ],
            ),
          ],
          const Divider(height: 22),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text('Visible para clientes'),
            value: product.active,
            onChanged: (value) =>
                _store.saveProduct(product.copyWith(active: value)),
          ),
        ],
      ),
    );
  }

  Widget _salesDashboard() {
    final now = DateTime.now();
    final dayStart = DateTime(now.year, now.month, now.day);
    final weekStart = dayStart.subtract(Duration(days: dayStart.weekday - 1));
    final monthStart = DateTime(now.year, now.month);
    final yearStart = DateTime(now.year);
    int localSince(DateTime start) => _sales
        .where((sale) => !sale.createdAt.isBefore(start))
        .fold(0, (total, sale) => total + sale.totalCents);
    int onlineSince(DateTime start) => _orders
        .where((order) => order.paid && !order.createdAt.isBefore(start))
        .fold(0, (total, order) => total + order.subtotalCents);
    int totalSince(DateTime start) => localSince(start) + onlineSince(start);
    final today = totalSince(dayStart);
    final week = totalSince(weekStart);
    final month = totalSince(monthStart);
    final year = totalSince(yearStart);
    final completedOnline = _orders.where((order) => order.paid).toList();
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: const Color(0xE8191B1F),
        border: Border.all(
          color: widget.brand.accentColor.withValues(alpha: .45),
        ),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LayoutBuilder(
            builder: (context, constraints) => constraints.maxWidth < 620
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _salesHeading(),
                      const SizedBox(height: 12),
                      _newSaleButton(),
                    ],
                  )
                : Row(
                    children: [
                      Expanded(child: _salesHeading()),
                      _newSaleButton(),
                    ],
                  ),
          ),
          const SizedBox(height: 18),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              _CommerceSummaryChip(
                icon: Icons.today_outlined,
                label: 'Hoy ${commerceMoney(today)}',
                color: widget.brand.accentColor,
              ),
              _CommerceSummaryChip(
                icon: Icons.date_range_outlined,
                label: 'Semana ${commerceMoney(week)}',
                color: const Color(0xFF4AA8FF),
              ),
              _CommerceSummaryChip(
                icon: Icons.calendar_month_outlined,
                label: 'Mes ${commerceMoney(month)}',
                color: const Color(0xFF20C77A),
              ),
              _CommerceSummaryChip(
                icon: Icons.insights_outlined,
                label: 'Año ${commerceMoney(year)}',
                color: const Color(0xFFBB86FC),
              ),
              _CommerceSummaryChip(
                icon: Icons.storefront_outlined,
                label: '${_sales.length} locales',
                color: const Color(0xFFFFB020),
              ),
              _CommerceSummaryChip(
                icon: Icons.language_rounded,
                label: '${completedOnline.length} virtuales',
                color: const Color(0xFFBB86FC),
              ),
            ],
          ),
          const SizedBox(height: 22),
          const Text(
            'Ventas en el local',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w900),
          ),
          const SizedBox(height: 8),
          if (_sales.isEmpty)
            const _CommerceEmptyMessage(
              icon: Icons.point_of_sale_outlined,
              message: 'Aún no hay ventas presenciales registradas.',
            )
          else
            for (final sale in _sales.take(30)) _saleRow(sale),
          const SizedBox(height: 18),
          Text(
            'Ventas virtuales (${completedOnline.length})',
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w900),
          ),
          const SizedBox(height: 8),
          if (completedOnline.isEmpty)
            const _CommerceEmptyMessage(
              icon: Icons.shopping_bag_outlined,
              message: 'Aún no hay ventas virtuales aprobadas.',
            )
          else
            for (final order in completedOnline.take(30)) _orderRow(order),
        ],
      ),
    );
  }

  Widget _salesHeading() => Row(
    children: [
      Icon(Icons.point_of_sale_rounded, color: widget.brand.accentColor),
      const SizedBox(width: 10),
      const Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Ventas',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900),
            ),
            SizedBox(height: 3),
            Text(
              'Control diario, semanal y mensual de ventas locales y virtuales.',
              style: TextStyle(color: Color(0xFFBFC2C7), fontSize: 12),
            ),
          ],
        ),
      ),
    ],
  );

  Widget _newSaleButton() => FilledButton.icon(
    onPressed: _openPointOfSale,
    icon: const Icon(Icons.add_shopping_cart_rounded),
    label: const Text('Nueva venta'),
  );

  Widget _salesSection() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        children: [
          const Expanded(
            child: Text(
              'Ventas presenciales',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w900),
            ),
          ),
          FilledButton.icon(
            onPressed: _openPointOfSale,
            icon: const Icon(Icons.add_shopping_cart_rounded),
            label: const Text('Abrir caja'),
          ),
        ],
      ),
      const SizedBox(height: 10),
      if (_sales.isEmpty)
        const _CommerceEmptyMessage(
          icon: Icons.point_of_sale_outlined,
          message: 'Aún no hay ventas presenciales registradas.',
        )
      else
        for (final sale in _sales) _saleRow(sale),
    ],
  );

  Widget _onlineOrdersSection() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        'Pedidos de clientes (${_orders.length})',
        style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w900),
      ),
      const SizedBox(height: 8),
      if (_orders.isEmpty)
        const _CommerceEmptyMessage(
          icon: Icons.shopping_bag_outlined,
          message: 'Aún no hay compras en línea registradas.',
        )
      else
        for (final order in _orders) _orderRow(order),
    ],
  );

  Widget _movementsSection() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Text(
        'Historial de inventario',
        style: TextStyle(fontSize: 17, fontWeight: FontWeight.w900),
      ),
      const SizedBox(height: 8),
      if (_movements.isEmpty)
        const _CommerceEmptyMessage(
          icon: Icons.history_rounded,
          message:
              'Los movimientos aparecerán al registrar o vender productos.',
        )
      else
        for (final movement in _movements.take(100))
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 4),
            leading: CircleAvatar(
              backgroundColor:
                  (movement.quantityDelta >= 0
                          ? const Color(0xFF20C77A)
                          : const Color(0xFFFF6268))
                      .withValues(alpha: .15),
              child: Icon(
                movement.quantityDelta >= 0
                    ? Icons.south_west_rounded
                    : Icons.north_east_rounded,
                color: movement.quantityDelta >= 0
                    ? const Color(0xFF20C77A)
                    : const Color(0xFFFF6268),
              ),
            ),
            title: Text(
              movement.productName,
              style: const TextStyle(fontWeight: FontWeight.w800),
            ),
            subtitle: Text(
              '${inventoryMovementLabel(movement.type)} · ${movement.reason}',
            ),
            trailing: Text(
              '${movement.quantityDelta > 0 ? '+' : ''}${movement.quantityDelta}\nSaldo ${movement.balanceAfter}',
              textAlign: TextAlign.end,
              style: const TextStyle(fontWeight: FontWeight.w900),
            ),
          ),
    ],
  );

  Widget _saleRow(PointOfSaleTicket sale) => Container(
    margin: const EdgeInsets.only(bottom: 8),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: const Color(0xFF22252A),
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: const Color(0xFF3A3E45)),
    ),
    child: Row(
      children: [
        CircleAvatar(
          backgroundColor: const Color(0xFF20C77A).withValues(alpha: .15),
          child: const Icon(
            Icons.receipt_long_rounded,
            color: Color(0xFF20C77A),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${sale.invoiceNumber} · ${sale.customerName}',
                style: const TextStyle(fontWeight: FontWeight.w900),
              ),
              Text(
                '${sale.totalUnits} unidades · ${sale.paymentMethod} · ${_commerceDate(sale.createdAt)}',
                style: const TextStyle(color: Color(0xFFBFC2C7), fontSize: 12),
              ),
            ],
          ),
        ),
        Text(
          commerceMoney(sale.totalCents),
          style: TextStyle(
            color: widget.brand.accentColor,
            fontWeight: FontWeight.w900,
          ),
        ),
        Tooltip(
          message: 'Abrir comprobante de la venta',
          child: OutlinedButton.icon(
            onPressed: () => _printPointOfSale(sale),
            icon: const Icon(Icons.receipt_long_outlined, size: 18),
            label: const Text('Recibo'),
          ),
        ),
      ],
    ),
  );

  Widget _orderRow(CommerceOrder order) => Container(
    margin: const EdgeInsets.only(bottom: 8),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: const Color(0xFF22252A),
      borderRadius: BorderRadius.circular(7),
      border: Border.all(color: const Color(0xFF3A3E45)),
    ),
    child: Row(
      children: [
        CircleAvatar(
          backgroundColor: widget.brand.accentColor.withValues(alpha: .15),
          foregroundColor: widget.brand.accentColor,
          child: const Icon(Icons.shopping_bag_outlined),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${order.productName} × ${order.quantity}',
                style: const TextStyle(fontWeight: FontWeight.w800),
              ),
              Text(
                '${order.clientName} · ${_commerceDate(order.createdAt)} · ${commerceMoney(order.subtotalCents)} · ${commerceStatusLabel(order.status)}',
                style: const TextStyle(color: Color(0xFFBFC2C7), fontSize: 12),
              ),
            ],
          ),
        ),
        Tooltip(
          message: 'Abrir factura o comprobante de la venta',
          child: OutlinedButton.icon(
            onPressed: () => _printReceipt(order),
            icon: const Icon(Icons.receipt_long_outlined, size: 18),
            label: const Text('Factura'),
          ),
        ),
        PopupMenuButton<CommerceOrderStatus>(
          tooltip: 'Actualizar pedido',
          onSelected: (status) => status == CommerceOrderStatus.delivered
              ? _deliver(order)
              : _store.updateOrderStatus(order.id, status),
          itemBuilder: (_) => const [
            PopupMenuItem(
              value: CommerceOrderStatus.preparing,
              child: Text('Preparando'),
            ),
            PopupMenuItem(
              value: CommerceOrderStatus.readyForPickup,
              child: Text('Listo para recoger'),
            ),
            PopupMenuItem(
              value: CommerceOrderStatus.delivered,
              child: Text('Validar retiro'),
            ),
            PopupMenuItem(
              value: CommerceOrderStatus.refunded,
              child: Text('Reembolsado'),
            ),
          ],
        ),
      ],
    ),
  );

  Future<void> _deliver(CommerceOrder order) async {
    final controller = TextEditingController();
    final code = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Validar retiro'),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          maxLength: 6,
          decoration: const InputDecoration(labelText: 'Código del cliente'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('Entregar'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (code == null) return;
    try {
      await _store.updateOrderStatus(
        order.id,
        CommerceOrderStatus.delivered,
        pickupCode: code,
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(error.toString())));
    }
  }

  Future<void> _printReceipt(CommerceOrder order) async {
    final bytes = await CommerceReceiptService().build(order);
    await Printing.layoutPdf(
      name: 'Factura-${order.receiptNumber}.pdf',
      onLayout: (_) async => bytes,
    );
  }

  String _commerceDate(DateTime value) =>
      '${value.day.toString().padLeft(2, '0')}/${value.month.toString().padLeft(2, '0')}/${value.year} ${value.hour.toString().padLeft(2, '0')}:${value.minute.toString().padLeft(2, '0')}';

  Future<void> _deleteProduct(CommerceProduct product) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Eliminar repuesto'),
        content: Text(
          '¿Eliminar ${product.name}? Dejará de aparecer inmediatamente en la pantalla de los clientes.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Eliminar'),
          ),
        ],
      ),
    );
    if (confirmed == true) await _store.deleteProduct(product.id);
  }

  Future<void> _addProduct([
    CommerceProduct? current,
    String initialBarcode = '',
  ]) async {
    var productImages = current?.photos.toList() ?? <Uint8List>[];
    Uint8List? imageBytes = productImages.isNotEmpty
        ? productImages.first
        : current?.imageBytes;
    final name = TextEditingController(text: current?.name ?? '');
    final brand = TextEditingController(text: current?.brand ?? '');
    final barcode = TextEditingController(
      text: current?.barcode ?? initialBarcode,
    );
    final sku = TextEditingController(text: current?.sku ?? '');
    final description = TextEditingController(text: current?.description ?? '');
    final partNumber = TextEditingController(text: current?.partNumber ?? '');
    final packageWeight = TextEditingController(
      text: current?.packageWeight ?? '',
    );
    final origin = TextEditingController(text: current?.origin ?? '');
    final oemCode = TextEditingController(text: current?.oemCode ?? '');
    final cost = TextEditingController(
      text: current == null ? '' : (current.costPriceCents ~/ 100).toString(),
    );
    final price = TextEditingController(
      text: current == null ? '' : (current.priceCents ~/ 100).toString(),
    );
    final stock = TextEditingController(text: current?.stock.toString() ?? '');
    final minimumStock = TextEditingController(
      text: current?.minimumStock.toString() ?? '3',
    );
    final supplier = TextEditingController(text: current?.supplier ?? '');
    final location = TextEditingController(text: current?.location ?? '');
    var category = switch (current?.category) {
      'Filtros' || 'Aceites' => 'Aceites y filtros',
      'Transmisión' => 'Otros',
      final value? => value,
      null => 'Motor',
    };
    var visibleForClients = current?.active ?? true;
    var productCondition = current?.productCondition ?? 'Nuevo';
    var includesPistons = current?.includesPistons ?? false;
    var includesRings = current?.includesRings ?? false;
    var isKit = current?.isKit ?? false;
    String? productValidation;
    final save = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 24,
          ),
          icon: Icon(
            Icons.inventory_2_outlined,
            color: widget.brand.accentColor,
          ),
          title: Text(
            current == null ? 'Registrar producto' : 'Editar producto',
          ),
          content: SizedBox(
            width: 640,
            child: SingleChildScrollView(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (productValidation != null)
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: const Color(0x33FF6268),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: const Color(0xFFFF8589)),
                      ),
                      child: Text(
                        productValidation!,
                        style: const TextStyle(
                          color: Color(0xFFFFB3B5),
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  InkWell(
                    borderRadius: BorderRadius.circular(16),
                    onTap: () async {
                      final picked = await FilePicker.platform.pickFiles(
                        type: FileType.image,
                        allowMultiple: true,
                        withData: true,
                      );
                      final photos =
                          picked?.files
                              .map((file) => file.bytes)
                              .whereType<Uint8List>()
                              .toList() ??
                          const <Uint8List>[];
                      if (photos.isEmpty) return;
                      setDialogState(() {
                        productImages = photos;
                        imageBytes = photos.first;
                      });
                    },
                    child: Container(
                      width: double.infinity,
                      height: 190,
                      clipBehavior: Clip.antiAlias,
                      decoration: BoxDecoration(
                        color: const Color(0xFF15181B),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: const Color(0xFF454A51),
                          style: BorderStyle.solid,
                        ),
                      ),
                      child: imageBytes == null
                          ? Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: const [
                                Icon(Icons.upload_rounded, size: 38),
                                SizedBox(height: 8),
                                Text(
                                  'Subir fotos del repuesto',
                                  style: TextStyle(fontWeight: FontWeight.w800),
                                ),
                                SizedBox(height: 4),
                                Text(
                                  'JPG, PNG o WEBP · selecciona la fotografía del producto',
                                  style: TextStyle(
                                    color: Color(0xFF969CA4),
                                    fontSize: 11,
                                  ),
                                ),
                              ],
                            )
                          : Stack(
                              fit: StackFit.expand,
                              children: [
                                // Muestra la foto completa, sin recortar la
                                // llanta ni cualquier otro repuesto.
                                Image.memory(
                                  imageBytes!,
                                  fit: BoxFit.contain,
                                  alignment: Alignment.center,
                                ),
                                Positioned(
                                  right: 10,
                                  top: 10,
                                  child: IconButton.filled(
                                    tooltip: 'Quitar imagen',
                                    onPressed: () => setDialogState(() {
                                      imageBytes = null;
                                      productImages = <Uint8List>[];
                                    }),
                                    style: IconButton.styleFrom(
                                      backgroundColor: const Color(0xDD111317),
                                    ),
                                    icon: const Icon(Icons.close_rounded),
                                  ),
                                ),
                              ],
                            ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: name,
                          scrollPadding: const EdgeInsets.only(bottom: 190),
                          decoration: const InputDecoration(
                            labelText: 'Nombre del producto *',
                            prefixIcon: Icon(Icons.sell_outlined),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: brand,
                          scrollPadding: const EdgeInsets.only(bottom: 190),
                          decoration: const InputDecoration(
                            labelText: 'Marca *',
                            prefixIcon: Icon(Icons.verified_outlined),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: barcode,
                          keyboardType: TextInputType.number,
                          scrollPadding: const EdgeInsets.only(bottom: 190),
                          decoration: const InputDecoration(
                            labelText: 'Código de barras',
                            prefixIcon: Icon(Icons.barcode_reader),
                            helperText: 'Escanea o escríbelo manualmente',
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: sku,
                          scrollPadding: const EdgeInsets.only(bottom: 190),
                          decoration: const InputDecoration(
                            labelText: 'Referencia / SKU',
                            prefixIcon: Icon(Icons.tag_rounded),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    initialValue: category,
                    decoration: const InputDecoration(
                      labelText: 'Categoría',
                      prefixIcon: Icon(Icons.category_outlined),
                    ),
                    items:
                        const [
                              'Motor',
                              'Frenos',
                              'Suspensión',
                              'Llantas',
                              'Eléctrico',
                              'Accesorios',
                              'Aceites y filtros',
                              'Otros',
                            ]
                            .map(
                              (value) => DropdownMenuItem(
                                value: value,
                                child: Text(value),
                              ),
                            )
                            .toList(),
                    onChanged: (value) =>
                        setDialogState(() => category = value ?? category),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: price,
                    keyboardType: TextInputType.number,
                    scrollPadding: const EdgeInsets.only(bottom: 190),
                    decoration: const InputDecoration(
                      labelText: 'Precio de venta COP *',
                      prefixIcon: Icon(Icons.payments_outlined),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: stock,
                    keyboardType: TextInputType.number,
                    scrollPadding: const EdgeInsets.only(bottom: 190),
                    decoration: const InputDecoration(
                      labelText: 'Unidades disponibles *',
                      helperText:
                          'Esta cantidad será la que vean y puedan comprar los clientes.',
                      prefixIcon: Icon(Icons.inventory_2_outlined),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: description,
                    maxLines: 4,
                    scrollPadding: const EdgeInsets.only(bottom: 190),
                    decoration: InputDecoration(
                      labelText: 'Descripción para el cliente',
                      prefixIcon: const Icon(Icons.description_outlined),
                      suffixIcon: description.text.trim().isEmpty
                          ? null
                          : IconButton(
                              tooltip: 'Borrar descripción',
                              onPressed: () => setDialogState(() {
                                description.clear();
                              }),
                              icon: const Icon(Icons.clear_rounded),
                            ),
                    ),
                    onChanged: (_) => setDialogState(() {}),
                  ),
                  const SizedBox(height: 10),
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    leading: Icon(
                      Icons.fact_check_outlined,
                      color: widget.brand.accentColor,
                    ),
                    title: const Text(
                      'Añadir detalles del producto',
                      style: TextStyle(fontWeight: FontWeight.w900),
                    ),
                    subtitle: const Text(
                      'Esta información aparecerá en “Ver detalles” para el cliente.',
                    ),
                    children: [
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: partNumber,
                              scrollPadding: const EdgeInsets.only(bottom: 190),
                              decoration: const InputDecoration(
                                labelText: 'Número de pieza',
                                prefixIcon: Icon(Icons.numbers_rounded),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: TextField(
                              controller: packageWeight,
                              scrollPadding: const EdgeInsets.only(bottom: 190),
                              decoration: const InputDecoration(
                                labelText: 'Peso del paquete',
                                hintText: 'Ej. 2.50 kg',
                                prefixIcon: Icon(Icons.scale_outlined),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      DropdownButtonFormField<String>(
                        initialValue: productCondition,
                        decoration: const InputDecoration(
                          labelText: 'Condición',
                          prefixIcon: Icon(Icons.verified_outlined),
                        ),
                        items: const ['Nuevo', 'Usado', 'Reacondicionado']
                            .map(
                              (value) => DropdownMenuItem(
                                value: value,
                                child: Text(value),
                              ),
                            )
                            .toList(),
                        onChanged: (value) => setDialogState(
                          () => productCondition = value ?? productCondition,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: origin,
                              scrollPadding: const EdgeInsets.only(bottom: 190),
                              decoration: const InputDecoration(
                                labelText: 'Origen',
                                hintText: 'Ej. Colombia, Asia',
                                prefixIcon: Icon(Icons.public_outlined),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: TextField(
                              controller: oemCode,
                              scrollPadding: const EdgeInsets.only(bottom: 190),
                              decoration: const InputDecoration(
                                labelText: 'Código OEM',
                                prefixIcon: Icon(Icons.qr_code_2_rounded),
                              ),
                            ),
                          ),
                        ],
                      ),
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        value: includesPistons,
                        title: const Text('Incluye pistones'),
                        onChanged: (value) =>
                            setDialogState(() => includesPistons = value),
                      ),
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        value: includesRings,
                        title: const Text('Incluye aros'),
                        onChanged: (value) =>
                            setDialogState(() => includesRings = value),
                      ),
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        value: isKit,
                        title: const Text('Es un kit'),
                        onChanged: (value) =>
                            setDialogState(() => isKit = value),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile.adaptive(
                    contentPadding: EdgeInsets.zero,
                    value: visibleForClients,
                    title: const Text(
                      'Publicar para clientes',
                      style: TextStyle(fontWeight: FontWeight.w800),
                    ),
                    subtitle: const Text(
                      'Aparecerá en la pantalla de repuestos del taller.',
                    ),
                    onChanged: (value) =>
                        setDialogState(() => visibleForClients = value),
                  ),
                  const SizedBox(height: 18),
                  LayoutBuilder(
                    builder: (context, constraints) => Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 10,
                      runSpacing: 10,
                      children: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('Cancelar'),
                        ),
                        FilledButton(
                          onPressed: () async {
                            final salePrice =
                                int.tryParse(price.text.trim()) ?? 0;
                            final units = int.tryParse(stock.text.trim());
                            if (name.text.trim().isEmpty ||
                                brand.text.trim().isEmpty ||
                                salePrice <= 0 ||
                                units == null ||
                                units < 0) {
                              setDialogState(
                                () => productValidation =
                                    'Revisa los campos obligatorios: nombre, marca, precio de venta y unidades disponibles.',
                              );
                              return;
                            }
                            final normalizedBarcode = barcode.text.trim();
                            if (normalizedBarcode.isNotEmpty) {
                              final duplicate = await _store.findByBarcode(
                                widget.workshopId,
                                normalizedBarcode,
                              );
                              if (duplicate != null &&
                                  duplicate.id != current?.id) {
                                setDialogState(
                                  () => productValidation =
                                      'El código de barras ya pertenece a ${duplicate.name}. Corrígelo antes de guardar.',
                                );
                                return;
                              }
                            }
                            Navigator.pop(context, true);
                          },
                          child: const Text('Guardar producto'),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (save == true) {
      final productName = name.text.trim();
      final productBrand = brand.text.trim();
      final salePrice = int.tryParse(price.text) ?? 0;
      final availableUnits = int.tryParse(stock.text) ?? -1;
      if (productName.isEmpty ||
          productBrand.isEmpty ||
          salePrice <= 0 ||
          availableUnits < 0) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Completa nombre, marca, precio de venta y unidades disponibles.',
              ),
            ),
          );
        }
      } else {
        final normalizedBarcode = barcode.text.trim();
        final duplicate = normalizedBarcode.isEmpty
            ? null
            : await _store.findByBarcode(widget.workshopId, normalizedBarcode);
        if (duplicate != null && duplicate.id != current?.id) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  'El código de barras ya pertenece a ${duplicate.name}.',
                ),
              ),
            );
          }
        } else {
          await _store.saveProduct(
            CommerceProduct(
              id: current?.id ?? CommerceStore.newProductId(),
              workshopId: widget.workshopId,
              name: productName,
              brand: productBrand,
              barcode: normalizedBarcode,
              sku: sku.text.trim(),
              partNumber: partNumber.text.trim(),
              packageWeight: packageWeight.text.trim(),
              productCondition: productCondition,
              origin: origin.text.trim(),
              oemCode: oemCode.text.trim(),
              includesPistons: includesPistons,
              includesRings: includesRings,
              isKit: isKit,
              category: category,
              description: description.text.trim(),
              costPriceCents: current?.costPriceCents ?? 0,
              priceCents: salePrice * 100,
              stock: availableUnits,
              minimumStock: current?.minimumStock ?? 0,
              supplier: current?.supplier ?? '',
              location: current?.location ?? '',
              active: visibleForClients,
              imagePath: current?.imagePath,
              imageBytes: imageBytes,
              imageGallery: productImages,
            ),
            movementReason: current == null
                ? 'Registro inicial del producto'
                : 'Actualización manual del producto',
          );
        }
      }
    }
    name.dispose();
    brand.dispose();
    barcode.dispose();
    sku.dispose();
    description.dispose();
    partNumber.dispose();
    packageWeight.dispose();
    origin.dispose();
    oemCode.dispose();
    cost.dispose();
    price.dispose();
    stock.dispose();
    minimumStock.dispose();
    supplier.dispose();
    location.dispose();
  }

  void _focusBarcodeScanner() {
    _searchController.clear();
    setState(() => _query = '');
    _searchFocusNode.requestFocus();
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
          'Lector listo: escanea el producto y el código aparecerá en la búsqueda.',
        ),
      ),
    );
  }

  Future<void> _handleBarcodeSearch(String value) async {
    final product = await _store.findByBarcode(widget.workshopId, value.trim());
    if (!mounted) return;
    if (product == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            value.trim().isEmpty
                ? 'Escribe o escanea un código.'
                : 'No existe un producto con el código ${value.trim()}.',
          ),
          action: value.trim().isEmpty
              ? null
              : SnackBarAction(
                  label: 'REGISTRAR',
                  onPressed: () => _addProduct(null, value.trim()),
                ),
        ),
      );
      return;
    }
    _searchController.text = product.barcode;
    setState(() => _query = product.barcode);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '${product.name} · ${product.brand} · ${commerceMoney(product.priceCents)} · ${product.stock} disponibles',
        ),
      ),
    );
  }

  Future<void> _printPointOfSale(PointOfSaleTicket sale) async {
    final bytes = await CommerceReceiptService().buildPointOfSale(sale);
    await Printing.layoutPdf(
      name: 'Venta-${sale.invoiceNumber}.pdf',
      onLayout: (_) async => bytes,
    );
  }

  Future<void> _openPointOfSale() async {
    if (_products.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Primero registra un producto.')),
      );
      return;
    }
    final quantities = <String, int>{};
    final search = TextEditingController();
    final customerName = TextEditingController();
    final customerDocument = TextEditingController();
    final customerPhone = TextEditingController();
    final discount = TextEditingController(text: '0');
    var paymentMethod = 'Efectivo';
    var productQuery = '';
    var processing = false;
    final sale = await showDialog<PointOfSaleTicket>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) {
          final available = _products.where((item) {
            if (item.stock <= 0) return false;
            final query = productQuery.trim().toLowerCase();
            if (query.isEmpty) return true;
            return '${item.name} ${item.brand} ${item.barcode} ${item.sku}'
                .toLowerCase()
                .contains(query);
          }).toList();
          final total = _products.fold<int>(
            0,
            (sum, item) => sum + item.priceCents * (quantities[item.id] ?? 0),
          );
          final units = quantities.values.fold<int>(0, (a, b) => a + b);
          final discountCents = (int.tryParse(discount.text) ?? 0) * 100;
          final payable = (total - discountCents).clamp(0, total);
          void addScanned(String value) {
            final scanned = _products.where(
              (item) => item.barcode.isNotEmpty && item.barcode == value.trim(),
            );
            if (scanned.isEmpty) {
              setDialogState(() => productQuery = value);
              return;
            }
            final product = scanned.first;
            if ((quantities[product.id] ?? 0) < product.stock) {
              setDialogState(() {
                quantities[product.id] = (quantities[product.id] ?? 0) + 1;
                search.clear();
                productQuery = '';
              });
            }
          }

          return AlertDialog(
            icon: Icon(
              Icons.point_of_sale_rounded,
              color: widget.brand.accentColor,
            ),
            title: const Text('Venta presencial'),
            content: SizedBox(
              width: 820,
              height: 620,
              child: Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: Column(
                      children: [
                        TextField(
                          controller: search,
                          autofocus: true,
                          onChanged: (value) =>
                              setDialogState(() => productQuery = value),
                          onSubmitted: addScanned,
                          decoration: const InputDecoration(
                            hintText: 'Escanea o busca producto o marca...',
                            prefixIcon: Icon(Icons.barcode_reader),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Expanded(
                          child: available.isEmpty
                              ? const Center(
                                  child: Text(
                                    'No se encontró el producto en el inventario.',
                                    textAlign: TextAlign.center,
                                  ),
                                )
                              : ListView.separated(
                                  itemCount: available.length,
                                  separatorBuilder: (_, _) => const Divider(),
                                  itemBuilder: (_, index) {
                                    final product = available[index];
                                    final quantity =
                                        quantities[product.id] ?? 0;
                                    return ListTile(
                                      contentPadding: EdgeInsets.zero,
                                      title: Text(
                                        product.name,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w800,
                                        ),
                                      ),
                                      subtitle: Text(
                                        '${product.brand} · ${commerceMoney(product.priceCents)} · ${product.stock} disponibles',
                                      ),
                                      trailing: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          IconButton(
                                            onPressed: quantity > 0
                                                ? () => setDialogState(
                                                    () =>
                                                        quantities[product.id] =
                                                            quantity - 1,
                                                  )
                                                : null,
                                            icon: const Icon(
                                              Icons.remove_circle_outline,
                                            ),
                                          ),
                                          SizedBox(
                                            width: 25,
                                            child: Text(
                                              '$quantity',
                                              textAlign: TextAlign.center,
                                              style: const TextStyle(
                                                fontWeight: FontWeight.w900,
                                              ),
                                            ),
                                          ),
                                          IconButton(
                                            onPressed: quantity < product.stock
                                                ? () => setDialogState(
                                                    () =>
                                                        quantities[product.id] =
                                                            quantity + 1,
                                                  )
                                                : null,
                                            icon: const Icon(
                                              Icons.add_circle_outline,
                                            ),
                                          ),
                                        ],
                                      ),
                                    );
                                  },
                                ),
                        ),
                      ],
                    ),
                  ),
                  const VerticalDivider(width: 28),
                  Expanded(
                    flex: 2,
                    child: SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const Text(
                            'Datos de la venta',
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                          const SizedBox(height: 10),
                          TextField(
                            controller: customerName,
                            decoration: const InputDecoration(
                              labelText: 'Cliente',
                              hintText: 'Consumidor final',
                            ),
                          ),
                          const SizedBox(height: 9),
                          TextField(
                            controller: customerDocument,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: 'Documento (opcional)',
                            ),
                          ),
                          const SizedBox(height: 9),
                          TextField(
                            controller: customerPhone,
                            keyboardType: TextInputType.phone,
                            decoration: const InputDecoration(
                              labelText: 'Celular (opcional)',
                            ),
                          ),
                          const SizedBox(height: 9),
                          DropdownButtonFormField<String>(
                            initialValue: paymentMethod,
                            decoration: const InputDecoration(
                              labelText: 'Medio de pago',
                            ),
                            items:
                                const [
                                      'Efectivo',
                                      'Nequi',
                                      'Daviplata',
                                      'Tarjeta',
                                      'Transferencia',
                                      'Mercado Pago',
                                      'Otro',
                                    ]
                                    .map(
                                      (value) => DropdownMenuItem(
                                        value: value,
                                        child: Text(value),
                                      ),
                                    )
                                    .toList(),
                            onChanged: (value) => setDialogState(
                              () => paymentMethod = value ?? paymentMethod,
                            ),
                          ),
                          const SizedBox(height: 9),
                          TextField(
                            controller: discount,
                            keyboardType: TextInputType.number,
                            onChanged: (_) => setDialogState(() {}),
                            decoration: const InputDecoration(
                              labelText: 'Descuento COP',
                            ),
                          ),
                          const Divider(height: 28),
                          Text('$units unidades'),
                          const SizedBox(height: 5),
                          Text('Subtotal: ${commerceMoney(total)}'),
                          if (discountCents > 0)
                            Text('Descuento: -${commerceMoney(discountCents)}'),
                          const SizedBox(height: 8),
                          Text(
                            'TOTAL ${commerceMoney(payable)}',
                            style: TextStyle(
                              color: widget.brand.accentColor,
                              fontSize: 24,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancelar'),
              ),
              FilledButton.icon(
                onPressed: units == 0 || processing
                    ? null
                    : () async {
                        setDialogState(() => processing = true);
                        try {
                          final ticket = await _store.completePointOfSale(
                            workshopId: widget.workshopId,
                            workshopName: widget.brand.name,
                            quantities: quantities,
                            customerName: customerName.text,
                            customerDocument: customerDocument.text,
                            customerPhone: customerPhone.text,
                            paymentMethod: paymentMethod,
                            discountCents: discountCents,
                          );
                          if (context.mounted) Navigator.pop(context, ticket);
                        } catch (error) {
                          setDialogState(() => processing = false);
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(error.toString())),
                            );
                          }
                        }
                      },
                icon: processing
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.check_circle_outline_rounded),
                label: Text(processing ? 'Registrando...' : 'Cobrar y guardar'),
              ),
            ],
          );
        },
      ),
    );
    search.dispose();
    customerName.dispose();
    customerDocument.dispose();
    customerPhone.dispose();
    discount.dispose();
    if (sale == null || !mounted) return;
    setState(() => _section = 1);
    final print = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.check_circle_rounded, color: Color(0xFF20C77A)),
        title: const Text('Venta registrada'),
        content: Text(
          '${sale.invoiceNumber}\n${sale.totalUnits} unidades · ${commerceMoney(sale.totalCents)}',
          textAlign: TextAlign.center,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cerrar'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.print_outlined),
            label: const Text('Imprimir comprobante'),
          ),
        ],
      ),
    );
    if (print == true) await _printPointOfSale(sale);
  }
}

class _CommerceSummaryChip extends StatelessWidget {
  const _CommerceSummaryChip({
    required this.icon,
    required this.label,
    required this.color,
  });
  final IconData icon;
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
    decoration: BoxDecoration(
      color: color.withValues(alpha: .12),
      borderRadius: BorderRadius.circular(24),
      border: Border.all(color: color.withValues(alpha: .35)),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 18, color: color),
        const SizedBox(width: 7),
        Text(label, style: const TextStyle(fontWeight: FontWeight.w800)),
      ],
    ),
  );
}

class _InventoryEmptyState extends StatelessWidget {
  const _InventoryEmptyState({
    required this.query,
    required this.accent,
    required this.onAdd,
  });
  final String query;
  final Color accent;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(28),
    decoration: BoxDecoration(
      color: const Color(0xFF22252A),
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: const Color(0xFF3A3E45)),
    ),
    child: Column(
      children: [
        Icon(Icons.search_off_rounded, size: 42, color: accent),
        const SizedBox(height: 10),
        Text(
          query.trim().isEmpty
              ? 'Aún no hay productos registrados'
              : 'No se encontró “${query.trim()}”',
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w900),
        ),
        const SizedBox(height: 5),
        const Text(
          'Puedes registrar el producto y asignarle marca, precio, existencias y código de barras.',
          textAlign: TextAlign.center,
          style: TextStyle(color: Color(0xFFAEB3BA)),
        ),
        const SizedBox(height: 14),
        FilledButton.icon(
          onPressed: onAdd,
          icon: const Icon(Icons.add_rounded),
          label: const Text('Registrar producto'),
        ),
      ],
    ),
  );
}

class _CommerceEmptyMessage extends StatelessWidget {
  const _CommerceEmptyMessage({required this.icon, required this.message});
  final IconData icon;
  final String message;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(24),
    decoration: BoxDecoration(
      color: const Color(0xFF22252A),
      borderRadius: BorderRadius.circular(16),
    ),
    child: Column(
      children: [
        Icon(icon, size: 36, color: const Color(0xFF8F959D)),
        const SizedBox(height: 8),
        Text(
          message,
          textAlign: TextAlign.center,
          style: const TextStyle(color: Color(0xFFBFC2C7)),
        ),
      ],
    ),
  );
}
