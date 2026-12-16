import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../networking/api_client.dart';
import 'commerce_models.dart';
import 'inventory_models.dart';

class CommerceStore {
  static const _productsKey = 'commerce_products_v1';
  static const _ordersKey = 'commerce_orders_v1';
  static const _commissionKey = 'commerce_commission_percent_v1';
  static const _movementsKey = 'commerce_inventory_movements_v1';
  static const _pointOfSaleKey = 'commerce_point_of_sale_v1';
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// UUID válido para que un producto nuevo pueda guardarse tanto localmente
  /// como en Supabase con el mismo identificador.
  static String newProductId() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes
        .map((value) => value.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  Future<List<CommerceProduct>> listProducts(String workshopId) async {
    final prefs = await SharedPreferences.getInstance();
    var all = _decodeList(
      prefs.getString(_productsKey),
    ).map(CommerceProduct.fromJson).toList();
    final cleaned = all.where((item) => !_isLegacyDemo(item)).toList();
    if (cleaned.length != all.length) {
      all = cleaned;
      await _saveProducts(all);
    }
    if (ApiClient.cloudEnabled && ApiClient().client.auth.currentUser != null) {
      final localForWorkshop = all
          .where((item) => item.workshopId == workshopId)
          .toList(growable: false);
      // Un administrador puede estar terminando una migración desde un
      // dispositivo antiguo. Un cliente no tiene permiso para esta escritura,
      // pero eso nunca debe impedirle leer el catálogo oficial.
      // v2 reintenta la migración de los catálogos creados antes de usar UUID.
      // Aquellas publicaciones permanecían solo en el teléfono porque Supabase
      // rechazaba su id local y el marcador anterior evitaba un nuevo intento.
      final migrationKey = 'commerce_cloud_migrated_v2_$workshopId';
      var migrationCompleted = prefs.getBool(migrationKey) ?? false;
      if (localForWorkshop.isNotEmpty && !migrationCompleted) {
        // Se insertan una por una. Así una publicación antigua dañada no evita
        // que las demás fotos y productos del teléfono lleguen a Supabase.
        // Conservamos la copia técnica hasta terminar: nunca se borra un
        // catálogo del celular mientras tenga registros sin sincronizar.
        var allUploaded = true;
        for (final product in localForWorkshop) {
          try {
            await ApiClient().client
                .from('products')
                .upsert(_cloudMigrationPayload(product));
          } catch (_) {
            allUploaded = false;
          }
        }
        if (allUploaded) {
          await prefs.setBool(migrationKey, true);
          migrationCompleted = true;
        }
      } else if (prefs.getBool(migrationKey) == null) {
        await prefs.setBool(migrationKey, true);
      }
      try {
        var rows = await ApiClient().client
            .from('products')
            .select()
            .eq('workshop_id', workshopId);
        var cloud = rows
            .map((row) => _cloudProduct(Map<String, dynamic>.from(row)))
            .toList();
        // Recuperación segura de publicaciones antiguas: si el producto sigue
        // guardado en este taller pero aún no existe en la nube, lo intentamos
        // publicar otra vez. Esto evita que el inventario muestre solamente
        // parte de los repuestos después de una migración o cambio de equipo.
        final missingFromCloud = localForWorkshop
            .where((local) {
              return !cloud.any(
                (remote) =>
                    remote.id == local.id ||
                    (remote.sku.isNotEmpty && remote.sku == local.sku),
              );
            })
            .toList(growable: false);
        var recoveredAny = false;
        for (final product in missingFromCloud) {
          try {
            await ApiClient().client
                .from('products')
                .upsert(_cloudMigrationPayload(product));
            recoveredAny = true;
          } catch (_) {
            // El cliente no tiene permiso para publicar y un producto dañado
            // no debe esconder los demás registros válidos del inventario.
          }
        }
        if (recoveredAny) {
          rows = await ApiClient().client
              .from('products')
              .select()
              .eq('workshop_id', workshopId);
          cloud = rows
              .map((row) => _cloudProduct(Map<String, dynamic>.from(row)))
              .toList();
        }
        // Supabase es la fuente oficial una vez completada la migración. Si
        // queda algún envío pendiente conservamos temporalmente ese producto
        // en el teléfono para reintentarlo, en vez de perderlo al actualizar.
        final withoutWorkshop = all
            .where((item) => item.workshopId != workshopId)
            .toList();
        final pendingLocal = migrationCompleted
            ? const <CommerceProduct>[]
            : localForWorkshop.where((local) {
                return !cloud.any(
                  (remote) =>
                      remote.id == local.id ||
                      (remote.sku.isNotEmpty && remote.sku == local.sku),
                );
              }).toList();
        all = [...withoutWorkshop, ...cloud, ...pendingLocal];
        await _saveProducts(all); // caché técnica, no fuente de verdad.
      } catch (_) {
        // No mostramos una copia antigua como si fuera el catálogo oficial.
        // Al volver a intentar se consultará de nuevo la nube.
        return const [];
      }
    }
    final items = all.where((item) => item.workshopId == workshopId).toList();
    items.sort((a, b) => a.name.compareTo(b.name));
    return items;
  }

  Future<void> saveProduct(
    CommerceProduct product, {
    String movementReason = 'Ajuste de inventario',
    InventoryMovementType movementType = InventoryMovementType.adjustment,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final all = _decodeList(
      prefs.getString(_productsKey),
    ).map(CommerceProduct.fromJson).toList();
    final barcode = product.barcode.trim();
    if (barcode.isNotEmpty &&
        all.any(
          (item) =>
              item.workshopId == product.workshopId &&
              item.id != product.id &&
              item.barcode == barcode,
        )) {
      throw StateError('El código de barras ya está registrado.');
    }
    final index = all.indexWhere((item) => item.id == product.id);
    final previousStock = index < 0 ? 0 : all[index].stock;
    index < 0 ? all.add(product) : all[index] = product;
    if (ApiClient.cloudEnabled && ApiClient().client.auth.currentUser != null) {
      // Con nube activa no se informa que una publicación fue guardada si la
      // base de datos la rechazó: el administrador puede corregir el error.
      await ApiClient().client.from('products').upsert(_cloudPayload(product));
    }
    await _saveProducts(
      all,
    ); // solo acelera la siguiente lectura; la nube manda.
    final difference = product.stock - previousStock;
    if (difference != 0) {
      await _appendMovement(
        InventoryMovement(
          id: 'movement-${DateTime.now().microsecondsSinceEpoch}',
          workshopId: product.workshopId,
          productId: product.id,
          productName: product.name,
          type: index < 0 ? InventoryMovementType.initial : movementType,
          quantityDelta: difference,
          balanceAfter: product.stock,
          reason: index < 0 ? 'Registro inicial del producto' : movementReason,
          createdAt: DateTime.now(),
        ),
      );
    }
    revision.value++;
  }

  Future<List<CommerceProduct>> findProducts(
    String workshopId,
    String query,
  ) async {
    final products = await listProducts(workshopId);
    final normalized = _normalize(query);
    if (normalized.isEmpty) return products;
    return products.where((product) {
      final searchable = _normalize(
        '${product.name} ${product.brand} ${product.barcode} '
        '${product.sku} ${product.category} ${product.description}',
      );
      return searchable.contains(normalized);
    }).toList();
  }

  Future<CommerceProduct?> findByBarcode(
    String workshopId,
    String barcode,
  ) async {
    final normalized = barcode.trim();
    if (normalized.isEmpty) return null;
    final products = await listProducts(workshopId);
    for (final product in products) {
      if (product.barcode == normalized) return product;
    }
    return null;
  }

  Future<void> deleteProduct(String productId) async {
    final prefs = await SharedPreferences.getInstance();
    final all =
        _decodeList(
            prefs.getString(_productsKey),
          ).map(CommerceProduct.fromJson).toList()
          ..removeWhere((item) => item.id == productId);
    if (ApiClient.cloudEnabled && ApiClient().client.auth.currentUser != null) {
      await ApiClient().client.from('products').delete().eq('id', productId);
    }
    await _saveProducts(all);
    revision.value++;
  }

  CommerceProduct _cloudProduct(Map<String, dynamic> row) => CommerceProduct(
    id: row['id'].toString(),
    workshopId: row['workshop_id'].toString(),
    name: row['name']?.toString() ?? '',
    category: row['category']?.toString() ?? 'Otros',
    description: row['description']?.toString() ?? '',
    priceCents: ((row['price'] as num?)?.toDouble() ?? 0).round() * 100,
    stock: (row['stock'] as num?)?.toInt() ?? 1,
    brand: row['brand']?.toString() ?? '',
    barcode: row['barcode']?.toString() ?? '',
    sku: row['sku']?.toString() ?? '',
    partNumber: row['part_number']?.toString() ?? '',
    packageWeight: row['package_weight']?.toString() ?? '',
    productCondition: row['product_condition']?.toString() ?? 'Nuevo',
    origin: row['origin']?.toString() ?? '',
    oemCode: row['oem_code']?.toString() ?? '',
    includesPistons: row['includes_pistons'] as bool? ?? false,
    includesRings: row['includes_rings'] as bool? ?? false,
    isKit: row['is_kit'] as bool? ?? false,
    active: row['is_active'] as bool? ?? true,
    imagePath: row['image_path']?.toString(),
    imageBytes: _decodeCloudImage(row['image_base64']),
    imageGallery: _decodeCloudGallery(row['image_gallery_base64']),
  );

  Map<String, dynamic> _cloudPayload(CommerceProduct product) => {
    'id': product.id,
    'workshop_id': product.workshopId,
    'name': product.name,
    'category': product.category,
    'description': product.description,
    'price': product.priceCents ~/ 100,
    'stock': product.stock,
    'brand': product.brand,
    'barcode': product.barcode,
    'sku': product.sku,
    'part_number': product.partNumber,
    'package_weight': product.packageWeight,
    'product_condition': product.productCondition,
    'origin': product.origin,
    'oem_code': product.oemCode,
    'includes_pistons': product.includesPistons,
    'includes_rings': product.includesRings,
    'is_kit': product.isKit,
    'is_active': product.active,
    'image_path': product.imagePath,
    'image_base64': product.imageBytes == null
        ? null
        : base64Encode(product.imageBytes!),
    'image_gallery_base64': product.photos.map(base64Encode).toList(),
  };

  Map<String, dynamic> _cloudMigrationPayload(CommerceProduct product) {
    final payload = _cloudPayload(product);
    if (!_isUuid(product.id)) payload.remove('id');
    return payload;
  }

  bool _isUuid(String value) => RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$',
  ).hasMatch(value);

  List<Uint8List> _decodeCloudGallery(dynamic value) {
    if (value is! List) return const [];
    return value.map(_decodeCloudImage).whereType<Uint8List>().toList();
  }

  Uint8List? _decodeCloudImage(dynamic value) {
    if (value == null || value.toString().isEmpty) return null;
    try {
      return base64Decode(value.toString());
    } catch (_) {
      return null;
    }
  }

  Future<void> purgeWorkshop(String workshopId) async {
    final prefs = await SharedPreferences.getInstance();
    final products =
        _decodeList(
            prefs.getString(_productsKey),
          ).map(CommerceProduct.fromJson).toList()
          ..removeWhere((item) => item.workshopId == workshopId);
    final orders =
        _decodeList(
            prefs.getString(_ordersKey),
          ).map(CommerceOrder.fromJson).toList()
          ..removeWhere((item) => item.workshopId == workshopId);
    final movements =
        _decodeList(
            prefs.getString(_movementsKey),
          ).map(InventoryMovement.fromJson).toList()
          ..removeWhere((item) => item.workshopId == workshopId);
    final pointOfSale =
        _decodeList(
            prefs.getString(_pointOfSaleKey),
          ).map(PointOfSaleTicket.fromJson).toList()
          ..removeWhere((item) => item.workshopId == workshopId);
    await _saveProducts(products);
    await _saveOrders(orders);
    await prefs.setString(
      _movementsKey,
      jsonEncode(movements.map((item) => item.toJson()).toList()),
    );
    await prefs.setString(
      _pointOfSaleKey,
      jsonEncode(pointOfSale.map((item) => item.toJson()).toList()),
    );
    revision.value++;
  }

  Future<List<CommerceOrder>> listOrders({
    String? workshopId,
    String? clientId,
  }) async {
    if (ApiClient.cloudEnabled && ApiClient().client.auth.currentUser != null) {
      try {
        var query = ApiClient().client
            .from('orders')
            .select(
              // Los recibos y pagos se consultan por separado cuando se abre
              // el detalle. Una relación secundaria sin permisos no puede
              // ocultar ventas reales del tablero del taller.
              '*, order_items(product_id, product_name, quantity, unit_price)',
            );
        if (workshopId != null) query = query.eq('workshop_id', workshopId);
        if (clientId != null) query = query.eq('client_id', clientId);
        final rows = await query.order('created_at', ascending: false);
        final cloud = (rows as List)
            .map((row) => _cloudOrder(Map<String, dynamic>.from(row)))
            .toList();
        await _saveOrders(cloud);
        return cloud;
      } catch (_) {
        // Como último respaldo consultamos el encabezado de la venta. Así una
        // venta confirmada sigue apareciendo de inmediato aun si el detalle
        // de un ítem antiguo quedó inconsistente en la nube.
        try {
          dynamic fallback = ApiClient().client.from('orders').select();
          if (workshopId != null) {
            fallback = fallback.eq('workshop_id', workshopId);
          }
          if (clientId != null) fallback = fallback.eq('client_id', clientId);
          final rows = await fallback.order('created_at', ascending: false);
          final cloud = (rows as List)
              .map((row) => _cloudOrder(Map<String, dynamic>.from(row)))
              .toList();
          await _saveOrders(cloud);
          return cloud;
        } catch (_) {
          // La nube es la fuente oficial: no mostramos pedidos locales de
          // otro momento si no logramos leer la base compartida.
          return const [];
        }
      }
    }
    final prefs = await SharedPreferences.getInstance();
    var items = _decodeList(
      prefs.getString(_ordersKey),
    ).map(CommerceOrder.fromJson);
    if (workshopId != null) {
      items = items.where((item) => item.workshopId == workshopId);
    }
    if (clientId != null) {
      items = items.where((item) => item.clientId == clientId);
    }
    final result = items.toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return result;
  }

  Future<CommerceOrder> createSandboxPurchase({
    required CommerceProduct product,
    required String workshopName,
    required String clientId,
    required String clientName,
    required int quantity,
    required String paymentMethod,
  }) async {
    if (!product.available || quantity < 1 || quantity > product.stock) {
      throw StateError('No hay existencias suficientes.');
    }
    if (ApiClient.cloudEnabled &&
        ApiClient().client.auth.currentUser != null &&
        _isUuid(product.id)) {
      final response = await ApiClient().client.rpc(
        'create_online_order',
        params: {
          'p_product_id': product.id,
          'p_quantity': quantity,
          'p_payment_method': paymentMethod,
        },
      );
      final cloud = Map<String, dynamic>.from(response as Map);
      final now =
          DateTime.tryParse(cloud['created_at']?.toString() ?? '') ??
          DateTime.now();
      final order = CommerceOrder(
        id: cloud['id'].toString(),
        workshopId: product.workshopId,
        workshopName: workshopName,
        clientId: clientId,
        clientName: clientName,
        productId: product.id,
        productName: product.name,
        quantity: quantity,
        unitPriceCents: product.priceCents,
        platformFeeCents:
            ((cloud['platform_fee'] as num?)?.toDouble() ?? 0).round() * 100,
        paymentMethod: cloud['payment_method']?.toString() ?? paymentMethod,
        status: CommerceOrderStatus.paid,
        pickupCode: '',
        receiptNumber: cloud['receipt_number']?.toString() ?? '',
        createdAt: now,
        updatedAt: now,
      );
      final prefs = await SharedPreferences.getInstance();
      final orders = await listOrders()
        ..removeWhere((item) => item.id == order.id);
      orders.add(order);
      await _saveOrders(orders);
      final all = _decodeList(
        prefs.getString(_productsKey),
      ).map(CommerceProduct.fromJson).toList();
      final index = all.indexWhere((item) => item.id == product.id);
      if (index >= 0) {
        all[index] = product.copyWith(stock: product.stock - quantity);
      }
      await _saveProducts(all);
      revision.value++;
      return order;
    }
    final now = DateTime.now();
    final random = Random.secure();
    final total = product.priceCents * quantity;
    final commission = (total * (await commissionPercent) / 100).round();
    final suffix = now.microsecondsSinceEpoch.toString();
    final order = CommerceOrder(
      id: 'order-$suffix',
      workshopId: product.workshopId,
      workshopName: workshopName,
      clientId: clientId,
      clientName: clientName,
      productId: product.id,
      productName: product.name,
      quantity: quantity,
      unitPriceCents: product.priceCents,
      platformFeeCents: commission,
      paymentMethod: paymentMethod,
      status: CommerceOrderStatus.paid,
      pickupCode: List.generate(6, (_) => random.nextInt(10)).join(),
      receiptNumber: 'CP-${now.year}-${suffix.substring(suffix.length - 8)}',
      createdAt: now,
      updatedAt: now,
      mercadoPagoId: 'TEST-${suffix.substring(suffix.length - 10)}',
    );
    final orders = await listOrders()
      ..add(order);
    await _saveOrders(orders);
    await saveProduct(
      product.copyWith(stock: product.stock - quantity),
      movementReason: 'Compra en línea ${order.receiptNumber}',
      movementType: InventoryMovementType.sale,
    );
    revision.value++;
    return order;
  }

  CommerceOrder _cloudOrder(Map<String, dynamic> row) {
    final items = row['order_items'] as List? ?? const [];
    final firstItem = items.isEmpty
        ? const <String, dynamic>{}
        : Map<String, dynamic>.from(items.first as Map);
    final receipts = row['receipts'] as List? ?? const [];
    final receipt = receipts.isEmpty
        ? const <String, dynamic>{}
        : Map<String, dynamic>.from(receipts.first as Map);
    final payments = row['payments'] as List? ?? const [];
    final payment = payments.isEmpty
        ? const <String, dynamic>{}
        : Map<String, dynamic>.from(payments.first as Map);
    final status = row['status']?.toString() ?? 'awaiting_payment';
    return CommerceOrder(
      id: row['id'].toString(),
      workshopId: row['workshop_id'].toString(),
      workshopName: 'Taller',
      clientId: row['client_id'].toString(),
      clientName: 'Cliente',
      productId: firstItem['product_id']?.toString() ?? '',
      productName:
          firstItem['product_name']?.toString() ??
          (row['sale_channel']?.toString() == 'local'
              ? 'Venta en el local'
              : 'Venta virtual'),
      quantity: (firstItem['quantity'] as num?)?.toInt() ?? 1,
      unitPriceCents:
          ((firstItem['unit_price'] as num?)?.toDouble() ??
                  (row['subtotal'] as num?)?.toDouble() ??
                  0)
              .round() *
          100,
      platformFeeCents:
          ((row['platform_fee'] as num?)?.toDouble() ?? 0).round() * 100,
      paymentMethod: row['payment_method']?.toString() ?? 'Pago virtual',
      status: CommerceOrderStatus.values.firstWhere(
        (value) => value.name == status,
        orElse: () => CommerceOrderStatus.awaitingPayment,
      ),
      pickupCode: '',
      receiptNumber: receipt['receipt_number']?.toString() ?? '',
      createdAt:
          DateTime.tryParse(row['created_at']?.toString() ?? '') ??
          DateTime.now(),
      updatedAt: DateTime.tryParse(row['updated_at']?.toString() ?? ''),
      mercadoPagoId: payment['provider_payment_id']?.toString(),
      dianInvoiceUrl: receipt['dian_invoice_url']?.toString(),
      cufe: receipt['cufe']?.toString(),
    );
  }

  Future<void> updateOrderStatus(
    String orderId,
    CommerceOrderStatus status, {
    String? pickupCode,
  }) async {
    final orders = await listOrders();
    final index = orders.indexWhere((item) => item.id == orderId);
    if (index < 0) throw StateError('Pedido no encontrado.');
    final current = orders[index];
    if (status == CommerceOrderStatus.delivered &&
        pickupCode?.trim() != current.pickupCode) {
      throw StateError('El código de entrega no coincide.');
    }
    orders[index] = current.copyWith(status: status, updatedAt: DateTime.now());
    await _saveOrders(orders);
    revision.value++;
  }

  Future<double> get commissionPercent async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getDouble(_commissionKey) ?? 5;
  }

  Future<void> setCommissionPercent(double value) async {
    if (value < 0 || value > 30) {
      throw ArgumentError.value(value, 'value', 'Debe estar entre 0 y 30.');
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_commissionKey, value);
    revision.value++;
  }

  Future<List<InventoryMovement>> listInventoryMovements(
    String workshopId, {
    String? productId,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    var items = _decodeList(
      prefs.getString(_movementsKey),
    ).map(InventoryMovement.fromJson);
    items = items.where((item) => item.workshopId == workshopId);
    if (productId != null) {
      items = items.where((item) => item.productId == productId);
    }
    return items.toList()..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  Future<List<PointOfSaleTicket>> listPointOfSaleTickets(
    String workshopId,
  ) async {
    if (ApiClient.cloudEnabled && ApiClient().client.auth.currentUser != null) {
      try {
        final rows = await ApiClient().client
            .from('orders')
            .select(
              '*, order_items(product_id, product_name, quantity, unit_price), '
              'receipts(receipt_number)',
            )
            .eq('workshop_id', workshopId)
            .eq('sale_channel', 'local')
            .order('created_at', ascending: false);
        final tickets = (rows as List)
            .map(
              (row) => _cloudPointOfSaleTicket(Map<String, dynamic>.from(row)),
            )
            .toList();
        final prefs = await SharedPreferences.getInstance();
        final all =
            _decodeList(prefs.getString(_pointOfSaleKey))
                .map(PointOfSaleTicket.fromJson)
                .where((item) => item.workshopId != workshopId)
                .toList()
              ..addAll(tickets);
        await prefs.setString(
          _pointOfSaleKey,
          jsonEncode(all.map((item) => item.toJson()).toList()),
        );
        return tickets;
      } catch (_) {
        // Con nube activa nunca presentamos una caja local antigua como dato
        // contable oficial: el siguiente botón Actualizar reintentará la consulta.
        return const [];
      }
    }
    final prefs = await SharedPreferences.getInstance();
    final items = _decodeList(prefs.getString(_pointOfSaleKey))
        .map(PointOfSaleTicket.fromJson)
        .where((item) => item.workshopId == workshopId)
        .toList();
    items.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return items;
  }

  Future<PointOfSaleTicket> completePointOfSale({
    required String workshopId,
    required String workshopName,
    required Map<String, int> quantities,
    required String customerName,
    required String customerDocument,
    required String customerPhone,
    required String paymentMethod,
    int discountCents = 0,
  }) async {
    if (quantities.values.fold<int>(0, (a, b) => a + b) <= 0) {
      throw StateError('Agrega por lo menos un producto a la venta.');
    }
    final products = await listProducts(workshopId);
    final lines = <PointOfSaleLine>[];
    final updated = <CommerceProduct>[];
    for (final entry in quantities.entries.where((item) => item.value > 0)) {
      final productIndex = products.indexWhere((item) => item.id == entry.key);
      if (productIndex < 0) {
        throw StateError('Uno de los productos no existe.');
      }
      final product = products[productIndex];
      if (entry.value > product.stock) {
        throw StateError('No hay existencias suficientes de ${product.name}.');
      }
      lines.add(
        PointOfSaleLine(
          productId: product.id,
          productName: product.name,
          brand: product.brand,
          barcode: product.barcode,
          quantity: entry.value,
          unitPriceCents: product.priceCents,
          costPriceCents: product.costPriceCents,
        ),
      );
      updated.add(product.copyWith(stock: product.stock - entry.value));
    }
    final now = DateTime.now();
    final suffix = now.microsecondsSinceEpoch.toString();
    final ticket = PointOfSaleTicket(
      id: 'pos-$suffix',
      workshopId: workshopId,
      workshopName: workshopName,
      invoiceNumber: 'PV-${now.year}-${suffix.substring(suffix.length - 8)}',
      customerName: customerName.trim().isEmpty
          ? 'Consumidor final'
          : customerName.trim(),
      customerDocument: customerDocument.trim(),
      customerPhone: customerPhone.trim(),
      paymentMethod: paymentMethod,
      lines: lines,
      discountCents: discountCents,
      createdAt: now,
    );
    if (ticket.discountCents < 0 ||
        ticket.discountCents > ticket.subtotalCents) {
      throw StateError('El descuento no puede superar el subtotal.');
    }

    if (ApiClient.cloudEnabled && ApiClient().client.auth.currentUser != null) {
      final response = await ApiClient().client.rpc(
        'create_local_sale',
        params: {
          'p_workshop_id': workshopId,
          'p_items': lines
              .map(
                (line) => {
                  'product_id': line.productId,
                  'quantity': line.quantity,
                },
              )
              .toList(),
          'p_payment_method': paymentMethod,
          'p_customer_name': ticket.customerName,
          'p_customer_document': customerDocument.trim(),
          'p_customer_phone': customerPhone.trim(),
          'p_discount': ticket.discountCents / 100,
        },
      );
      final cloud = Map<String, dynamic>.from(response as Map);
      final saved = PointOfSaleTicket(
        id: cloud['id']?.toString() ?? ticket.id,
        workshopId: workshopId,
        workshopName: workshopName,
        invoiceNumber:
            cloud['receipt_number']?.toString() ?? ticket.invoiceNumber,
        customerName: ticket.customerName,
        customerDocument: ticket.customerDocument,
        customerPhone: ticket.customerPhone,
        paymentMethod: cloud['payment_method']?.toString() ?? paymentMethod,
        lines: lines,
        discountCents: ticket.discountCents,
        createdAt:
            DateTime.tryParse(cloud['created_at']?.toString() ?? '') ?? now,
      );
      final prefs = await SharedPreferences.getInstance();
      final sales =
          _decodeList(prefs.getString(_pointOfSaleKey))
              .map(PointOfSaleTicket.fromJson)
              .where((item) => item.id != saved.id)
              .toList()
            ..add(saved);
      await prefs.setString(
        _pointOfSaleKey,
        jsonEncode(sales.map((item) => item.toJson()).toList()),
      );
      revision.value++;
      return saved;
    }
    final prefs = await SharedPreferences.getInstance();
    final allProducts = _decodeList(
      prefs.getString(_productsKey),
    ).map(CommerceProduct.fromJson).toList();
    for (final product in updated) {
      final index = allProducts.indexWhere((item) => item.id == product.id);
      if (index >= 0) allProducts[index] = product;
      final quantity = quantities[product.id] ?? 0;
      await _appendMovement(
        InventoryMovement(
          id: 'movement-${product.id}-${now.microsecondsSinceEpoch}',
          workshopId: workshopId,
          productId: product.id,
          productName: product.name,
          type: InventoryMovementType.sale,
          quantityDelta: -quantity,
          balanceAfter: product.stock,
          reason: 'Venta presencial ${ticket.invoiceNumber}',
          createdAt: now,
          reference: ticket.invoiceNumber,
        ),
      );
    }
    await _saveProducts(allProducts);
    final sales = _decodeList(
      prefs.getString(_pointOfSaleKey),
    ).map(PointOfSaleTicket.fromJson).toList()..add(ticket);
    await prefs.setString(
      _pointOfSaleKey,
      jsonEncode(sales.map((item) => item.toJson()).toList()),
    );
    revision.value++;
    return ticket;
  }

  Future<void> _saveProducts(List<CommerceProduct> items) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _productsKey,
      jsonEncode(items.map((item) => item.toJson()).toList()),
    );
  }

  Future<void> _saveOrders(List<CommerceOrder> items) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _ordersKey,
      jsonEncode(items.map((item) => item.toJson()).toList()),
    );
  }

  Future<void> _appendMovement(InventoryMovement movement) async {
    final prefs = await SharedPreferences.getInstance();
    final items = _decodeList(
      prefs.getString(_movementsKey),
    ).map(InventoryMovement.fromJson).toList()..add(movement);
    await prefs.setString(
      _movementsKey,
      jsonEncode(items.map((item) => item.toJson()).toList()),
    );
  }

  PointOfSaleTicket _cloudPointOfSaleTicket(Map<String, dynamic> row) {
    final items = (row['order_items'] as List? ?? const [])
        .map((item) => Map<String, dynamic>.from(item as Map))
        .map(
          (item) => PointOfSaleLine(
            productId: item['product_id']?.toString() ?? '',
            productName: item['product_name']?.toString() ?? '',
            brand: '',
            barcode: '',
            quantity: (item['quantity'] as num?)?.toInt() ?? 0,
            unitPriceCents:
                ((item['unit_price'] as num?)?.toDouble() ?? 0).round() * 100,
            costPriceCents: 0,
          ),
        )
        .toList();
    final receipts = row['receipts'] as List? ?? const [];
    final receipt = receipts.isEmpty
        ? const <String, dynamic>{}
        : Map<String, dynamic>.from(receipts.first as Map);
    return PointOfSaleTicket(
      id: row['id']?.toString() ?? '',
      workshopId: row['workshop_id']?.toString() ?? '',
      workshopName: 'Taller',
      invoiceNumber: receipt['receipt_number']?.toString() ?? '',
      customerName:
          row['counter_customer_name']?.toString() ?? 'Consumidor final',
      customerDocument: row['counter_customer_document']?.toString() ?? '',
      customerPhone: row['counter_customer_phone']?.toString() ?? '',
      paymentMethod: row['payment_method']?.toString() ?? 'Efectivo',
      lines: items,
      discountCents: ((row['discount'] as num?)?.toDouble() ?? 0).round() * 100,
      createdAt:
          DateTime.tryParse(row['created_at']?.toString() ?? '') ??
          DateTime.now(),
    );
  }

  List<Map<String, dynamic>> _decodeList(String? source) {
    if (source == null || source.isEmpty) return [];
    try {
      return (jsonDecode(source) as List)
          .map((item) => Map<String, dynamic>.from(item as Map))
          .toList();
    } catch (_) {
      return [];
    }
  }

  bool _isLegacyDemo(CommerceProduct item) =>
      item.id.endsWith('-spark') ||
      item.id.endsWith('-brake') ||
      item.id.endsWith('-tire') ||
      item.id.endsWith('-oil');

  String _normalize(String value) => value
      .trim()
      .toLowerCase()
      .replaceAll('á', 'a')
      .replaceAll('é', 'e')
      .replaceAll('í', 'i')
      .replaceAll('ó', 'o')
      .replaceAll('ú', 'u');
}
