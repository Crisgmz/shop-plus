import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import '../../../core/web/kv_store.dart';
import '../../auth/presentation/auth_providers.dart';
import '../../settings/presentation/settings_providers.dart';
import '../../../shared/packaging/product_packaging.dart';
import '../data/sales_repository.dart';

final salesSearchProvider = StateProvider<String>((ref) => '');
final salesSelectedCategoryProvider = StateProvider<String?>((ref) => null);

/// True si la sucursal actual tiene una secuencia NCF de [receiptType] activa,
/// vigente y con stock. Si la vista no existe o falla, devuelve false (nunca
/// asume que hay comprobantes disponibles).
final ncfSequenceAvailableProvider =
    FutureProvider.autoDispose.family<bool, String>((ref, receiptType) async {
  final client = ref.watch(supabaseClientProvider);
  try {
    final rows = await client
        .from('vw_ncf_stock')
        .select('remaining, is_active, is_expired')
        .eq('receipt_type', receiptType)
        .eq('is_active', true)
        .eq('is_expired', false);
    return (rows as List).any((row) {
      final remaining = (row['remaining'] as num?)?.toInt();
      return remaining == null || remaining > 0; // null = secuencia sin tope
    });
  } catch (_) {
    return false;
  }
});

/// Prefijo NCF que se va a usar por cada tipo de comprobante en la sucursal
/// actual (ej. `consumer_final` → `B02`, o `E32` si esa es la activa).
///
/// Espeja la elección de `assign_next_ncf` (migración 63 de flutter_shop+, la
/// que corre en la base compartida): secuencia activa, vigente y con
/// capacidad, filtrada por la modalidad e-CF de la empresa (`physical` → sin
/// serie E, `electronic` → solo E, `hybrid` → las dos, prefiriendo la E) y,
/// a igual serie, la de menor número siguiente. Así el POS muestra la serie
/// con la que realmente sale la factura. Un tipo sin secuencia disponible no
/// aparece en el mapa.
final activeNcfPrefixesProvider =
    FutureProvider.autoDispose<Map<String, String>>((ref) async {
  final client = ref.watch(supabaseClientProvider);
  try {
    final branchId = await client.rpc('current_branch_id');
    if (branchId == null) return const {};
    // La RLS filtra company_ecf_settings a la empresa del usuario. Sin fila
    // (e-CF nunca configurado) la modalidad es física, igual que en el RPC.
    final mode = await ref.watch(companyEcfSettingsProvider.future).then(
          (s) => s?.mode ?? 'physical',
          onError: (_) => 'physical',
        );
    final rows = await client
        .from('vw_ncf_stock')
        .select(
          'receipt_type, prefix, next_number, current_number, '
          'sequence_start, sequence_end, status, is_expired',
        )
        .eq('branch_id', branchId)
        .eq('is_active', true)
        .eq('is_expired', false);

    int? asInt(dynamic v) => (v as num?)?.toInt();
    final best = <String, ({String prefix, int next})>{};
    for (final raw in rows as List) {
      final row = Map<String, dynamic>.from(raw as Map);
      if ((row['status'] ?? 'active').toString() != 'active') continue;
      final prefix = (row['prefix'] ?? '').toString().trim();
      if (prefix.isEmpty) continue;
      final electronic = prefix.startsWith('E');
      if (mode == 'physical' && electronic) continue;
      if (mode == 'electronic' && !electronic) continue;
      // Siguiente número efectivo, igual que el RPC cuando next_number es NULL.
      final start = asInt(row['sequence_start']) ?? 1;
      final current = asInt(row['current_number']) ?? 0;
      final next = asInt(row['next_number']) ??
          (start > current + 1 ? start : current + 1);
      final end = asInt(row['sequence_end']);
      if (end != null && next > end) continue;
      final type = (row['receipt_type'] ?? '').toString();
      final previous = best[type];
      // La serie E gana siempre (en híbrido el RPC la prefiere); a igual
      // serie, el número más bajo.
      final previousElectronic = previous?.prefix.startsWith('E') ?? false;
      if (previous == null ||
          (electronic && !previousElectronic) ||
          (electronic == previousElectronic && next < previous.next)) {
        best[type] = (prefix: prefix, next: next);
      }
    }
    return {for (final e in best.entries) e.key: e.value.prefix};
  } catch (_) {
    return const {};
  }
});

/// Serie tradicional por tipo: la que se muestra mientras carga la activa.
const _defaultNcfSeries = {
  'consumer_final': 'B02',
  'fiscal_credit': 'B01',
  'governmental': 'B15',
  'special': 'B14',
  'export': 'B16',
};

/// Serie que se muestra al lado del tipo de comprobante: la de la secuencia
/// que la venta va a consumir (B02, o E32 si esa es la activa). Mientras
/// carga, la tradicional; sin secuencia disponible, se avisa. La usan el POS y
/// la conversión de cotizaciones, que asignan el NCF con el mismo RPC.
String ncfSeriesLabel(
  AsyncValue<Map<String, String>> prefixes,
  String receiptType,
) {
  return prefixes.when(
    data: (map) => map[receiptType] ?? 'sin secuencia',
    loading: () => _defaultNcfSeries[receiptType] ?? '',
    error: (_, _) => _defaultNcfSeries[receiptType] ?? '',
  );
}

/// Comprobante con el que arranca cada venta nueva del POS.
///
/// Sale de Ajustes → Fiscal ("Tipo de comprobante por defecto",
/// `branch_fiscal_settings.default_receipt_type`). Si ese tipo necesita NCF y
/// la sucursal no tiene secuencia disponible, cae a 'none' (sin comprobante)
/// en vez de dejar que la venta falle al cobrar.
final posDefaultReceiptTypeProvider =
    FutureProvider.autoDispose<String>((ref) async {
  String configured;
  try {
    final fiscal =
        await ref.watch(settingsRepositoryProvider).fetchBranchFiscalSettings();
    configured = fiscal?.defaultReceiptType.trim() ?? '';
  } catch (_) {
    configured = '';
  }
  if (configured.isEmpty) configured = 'none';
  if (configured == 'none') return 'none';

  final available =
      await ref.watch(ncfSequenceAvailableProvider(configured).future);
  return available ? configured : 'none';
});

/// Modo del POS: venta normal o registro de devolución (PRD F5).
enum PosMode { sale, returnMode }

final posModeProvider = StateProvider<PosMode>((ref) => PosMode.sale);

/// Snapshot del carrito + cabecera de la venta en curso.
///
/// El POS guarda este snapshot al salir de la pantalla (en `dispose`) y lo
/// restaura al volver (en `initState`). Así, si el cajero arma una venta y
/// navega a otra sección, no pierde lo que estaba haciendo. El provider NO es
/// autoDispose a propósito: debe sobrevivir mientras la app esté abierta.
class SaleDraft {
  const SaleDraft({
    this.items = const [],
    this.receiptType = 'none',
    this.paymentMethod,
    this.clientId,
    this.notes = '',
    this.heldSaleId,
    this.returnOriginalSaleId,
  });

  final List<SaleCartItem> items;
  final String receiptType;
  final String? paymentMethod;
  final String? clientId;
  final String notes;

  /// Id de la cuenta GUARDADA (venta `pending`) que se reabrió en el POS. Se
  /// setea desde el historial al "Reabrir" y viaja con el draft (sobrevive
  /// recargas en web). Al completar la venta, el POS descarta esa pendiente
  /// (devuelve su stock reservado) antes de registrar la venta real, para no
  /// duplicar la cuenta ni el stock. Null en una venta nueva normal.
  final String? heldSaleId;

  /// Venta original de una devolución en curso. Viaja con el borrador: sin
  /// esto, salir y volver al POS dejaba la devolución sin enlazar (sin tope,
  /// sin ajuste de crédito ni nota de crédito).
  final String? returnOriginalSaleId;

  bool get isEmpty => items.isEmpty;
}

/// El provider se hidrata del store al crearse: en web lee de localStorage,
/// así el carrito sobrevive una recarga de página (F5 / banner "Actualizar"),
/// no solo la navegación entre secciones.
final saleDraftProvider = StateProvider<SaleDraft>(
  (ref) => _decodeSaleDraft(kvRead(_saleDraftKey)) ?? const SaleDraft(),
);

const _saleDraftKey = 'bpw.sale_draft.v1';

/// Borra el borrador persistido (store global). Usar al cambiar de usuario:
/// la clave NO es por-usuario, así que sin esto el carrito del usuario anterior
/// reaparece para el siguiente. El caller debe invalidar `saleDraftProvider`
/// después para que la memoria también se limpie.
void clearSaleDraftStore() => kvRemove(_saleDraftKey);

/// Persiste el borrador en el store. Llamar tras cada cambio del carrito.
/// Si el carrito quedó vacío y sin datos de cabecera, borra la entrada.
void saveSaleDraftToStore(SaleDraft draft) {
  if (draft.items.isEmpty &&
      draft.notes.isEmpty &&
      draft.clientId == null &&
      draft.paymentMethod == null &&
      draft.heldSaleId == null) {
    kvRemove(_saleDraftKey);
  } else {
    kvWrite(_saleDraftKey, _encodeSaleDraft(draft));
  }
}

String _encodeSaleDraft(SaleDraft d) => jsonEncode({
      'receiptType': d.receiptType,
      'paymentMethod': d.paymentMethod,
      'clientId': d.clientId,
      'notes': d.notes,
      'heldSaleId': d.heldSaleId,
      'returnOriginalSaleId': d.returnOriginalSaleId,
      'items': [
        for (final it in d.items)
          {
            'product': _salesProductToJson(it.product),
            'quantity': it.quantity,
            'unitPrice': it.unitPrice,
            'discountPct': it.discountPct,
            'imeis': it.imeis,
            'priceTier': it.priceTier,
            // Presentación de la línea. Sin esto, "2 Cajas" volvería como 2
            // unidades al recargar la página y se cobraría de menos.
            'uom': it.uom.dbValue,
            // Precio de caja escrito a mano: sin esto, recargar la página lo
            // devolvería al precio configurado y cobraría otra cosa.
            'presentationPrice': it.presentationPriceOverride,
            // Precio con ITBIS escrito en B02 (migración 99).
            'taxInclusive': it.taxInclusive,
            'inclusivePrice': it.inclusivePriceOverride,
          },
      ],
    });

SaleDraft? _decodeSaleDraft(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  try {
    final map = jsonDecode(raw) as Map<String, dynamic>;
    final items = <SaleCartItem>[
      for (final e in (map['items'] as List? ?? const []))
        if (e is Map<String, dynamic>)
          SaleCartItem(
            product:
                _salesProductFromJson(e['product'] as Map<String, dynamic>),
            quantity: (e['quantity'] as num).toDouble(),
            unitPrice: (e['unitPrice'] as num?)?.toDouble(),
            discountPct: (e['discountPct'] as num?)?.toDouble() ?? 0,
            imeis: (e['imeis'] as List?)
                    ?.map((x) => x.toString())
                    .toList(growable: false) ??
                const <String>[],
            priceTier: e['priceTier']?.toString() ?? 'retail',
            uom: PackagingUom.fromDb(e['uom']?.toString()),
            presentationPriceOverride:
                (e['presentationPrice'] as num?)?.toDouble(),
            taxInclusive: e['taxInclusive'] == true,
            inclusivePriceOverride: (e['inclusivePrice'] as num?)?.toDouble(),
          ),
    ];
    return SaleDraft(
      items: items,
      receiptType: map['receiptType']?.toString() ?? 'none',
      paymentMethod: map['paymentMethod']?.toString(),
      clientId: map['clientId']?.toString(),
      notes: map['notes']?.toString() ?? '',
      heldSaleId: map['heldSaleId']?.toString(),
      returnOriginalSaleId: map['returnOriginalSaleId']?.toString(),
    );
  } catch (_) {
    // JSON corrupto o de una versión vieja del modelo: empezar limpio.
    return null;
  }
}

Map<String, dynamic> _salesProductToJson(SalesProduct p) => {
      'id': p.id,
      'name': p.name,
      'sku': p.sku,
      'barcode': p.barcode,
      'category_id': p.categoryId,
      'category_name': p.categoryName,
      'price': p.price,
      'cost': p.cost,
      'tax_rate': p.taxRate,
      'stock': p.stock,
      'is_active': p.isActive,
      'price_tier_1': p.priceTier1,
      'price_tier_2': p.priceTier2,
      'price_tier_3': p.priceTier3,
      'price_tier_4': p.priceTier4,
      'price_tier_5': p.priceTier5,
      'price_tier_6': p.priceTier6,
      'price_tier_7': p.priceTier7,
      'price_tier_8': p.priceTier8,
      'price_tier_9': p.priceTier9,
      'price_tier_10': p.priceTier10,
      'image_url': p.imageUrl,
      'imeis': p.imeis,
      // Todo lo que cambia la plata o el inventario de una línea. Sin estas
      // banderas un borrador restaurado cobraba ITBIS a un producto exento o
      // encima de un precio que ya lo incluía; sin el empaque, una caja
      // volvía como una unidad.
      'is_service': p.isService,
      'is_tax_exempt': p.isTaxExempt,
      'allow_negative_stock': p.allowNegativeStock,
      'price_includes_tax': p.priceIncludesTax,
      'track_inventory': p.trackInventory,
      ...p.packaging.toMap(),
    };

SalesProduct _salesProductFromJson(Map<String, dynamic> m) {
  // SalesProduct.fromMap deriva categoryName del mapa categoryNames; le
  // pasamos el par guardado para reconstruirlo idéntico.
  final categoryId = m['category_id']?.toString();
  final categoryName = m['category_name']?.toString();
  return SalesProduct.fromMap(m, {
    if (categoryId != null && categoryName != null) categoryId: categoryName,
  });
}

final salesRepositoryProvider = Provider<SalesRepository>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return SalesRepository(client);
});

final salesCategoriesProvider = FutureProvider<List<SalesCategory>>((
  ref,
) async {
  final repository = ref.watch(salesRepositoryProvider);
  return repository.fetchCategories();
});

final salesProductsProvider = FutureProvider<List<SalesProduct>>((ref) async {
  final repository = ref.watch(salesRepositoryProvider);
  return repository.fetchProducts();
});

final salesClientsProvider = FutureProvider<List<SalesClient>>((ref) async {
  final repository = ref.watch(salesRepositoryProvider);
  return repository.fetchClients();
});

/// Productos filtrados por búsqueda + categoría, memoizado.
///
/// Antes el POS llamaba `_filterProducts(...)` en cada `build()` — un
/// O(n) por keystroke aunque la búsqueda no hubiera cambiado. Riverpod
/// cachea el resultado mientras los inputs no cambien.
final salesFilteredProductsProvider =
    Provider<List<SalesProduct>>((ref) {
  final productsAsync = ref.watch(salesProductsProvider);
  final products = productsAsync.valueOrNull;
  if (products == null) return const <SalesProduct>[];

  final rawQuery = ref.watch(salesSearchProvider).trim().toLowerCase();
  final categoryId = ref.watch(salesSelectedCategoryProvider);

  return products.where((p) {
    // Mostramos productos aunque tengan stock 0 (se ven con cantidad 0); solo
    // ocultamos los inactivos. El bloqueo de venta sin stock, si aplica, lo
    // maneja el setting "No permitir venta sin stock" al agregar al carrito.
    if (!p.isActive) return false;
    if (categoryId != null && p.categoryId != categoryId) return false;
    if (rawQuery.isEmpty) return true;
    return p.name.toLowerCase().contains(rawQuery) ||
        (p.sku?.toLowerCase().contains(rawQuery) ?? false) ||
        (p.barcode?.toLowerCase().contains(rawQuery) ?? false);
  }).toList(growable: false);
});

/// Map clientId → SalesClient para lookups O(1) en el POS.
/// Antes el POS hacía `clients.firstWhere((c) => c.id == _clientId)` en
/// cada cambio de cliente; con 1000+ clientes era O(n).
final salesClientsByIdProvider = Provider<Map<String, SalesClient>>((ref) {
  final clients = ref.watch(salesClientsProvider).valueOrNull ?? const [];
  return {for (final c in clients) c.id: c};
});

/// La base cobra las líneas B02 desde el precio CON ITBIS (migración 99:
/// `sale_items.inclusive_price`). Sin ella la app calcula como antes, para
/// que la pantalla y lo que registra el servidor siempre coincidan.
final inclusivePricingSupportedProvider = FutureProvider<bool>((ref) async {
  final client = ref.watch(supabaseClientProvider);
  try {
    await client.from('sale_items').select('inclusive_price').limit(1);
    return true;
  } on PostgrestException {
    return false;
  } catch (_) {
    return false;
  }
});
