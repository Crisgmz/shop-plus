import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/theme/tokens.dart';
import '../../../shared/errors/friendly_error.dart';
import '../../../shared/formatters/formatters.dart';
import '../../../shared/responsive/responsive_layout.dart';
import '../../cash_register/presentation/cash_register_providers.dart';
import '../../cobros/presentation/cobros_providers.dart';
import '../../sales/presentation/cart_line_tile.dart'
    show PriceTypeOption, priceTierLabel, priceTypeOptionsFor;
import '../../sales/presentation/sales_providers.dart' show posDefaultReceiptTypeProvider;
import '../../settings/presentation/app_settings_providers.dart';
import '../data/quotations_models.dart';
import '../../../shared/packaging/product_packaging.dart';
import 'convert_payment_dialog.dart';
import 'quotations_providers.dart';

class QuotationCreatePage extends ConsumerStatefulWidget {
  const QuotationCreatePage({super.key, this.quoteId});

  final String? quoteId;

  bool get isEditing => quoteId != null && quoteId!.isNotEmpty;

  @override
  ConsumerState<QuotationCreatePage> createState() =>
      _QuotationCreatePageState();
}

class _QuotationCreatePageState extends ConsumerState<QuotationCreatePage> {
  final _searchController = TextEditingController();
  final _notesController = TextEditingController();

  /// Las notas ocupan una sola línea hasta que se tocan: con el foco crecen a
  /// cuatro, para no comerse el alto del panel mientras no se usan.
  final _notesFocus = FocusNode();
  final List<QuoteDraftLine> _items = [];

  String? _clientId;

  /// Nombre escrito a mano cuando no se eligió un cliente del catálogo.
  String? _clientName;
  DateTime _validUntil = DateTime.now().add(const Duration(days: 15));
  QuoteStatus _status = QuoteStatus.draft;
  bool _isSubmitting = false;
  bool _isBootstrapping = false;
  bool _didBootstrap = false;
  // Cuando se guarda una cotización nueva, navegamos a su vista de edición.
  // En ese caso NO debemos volver a guardar el borrador en dispose (sería
  // restaurar líneas ya guardadas la próxima vez que se cree una nueva).
  bool _skipDraftPersist = false;
  String? _quoteCode;
  DateTime? _createdAt;
  String? _convertedSaleId;

  double get _subtotal => QuotationsMath.round2(
    _items.fold<double>(0, (sum, item) => sum + item.lineSubtotal),
  );
  double get _tax => QuotationsMath.round2(
    _items.fold<double>(0, (sum, item) => sum + item.lineTax),
  );
  double get _total => QuotationsMath.round2(_subtotal + _tax);

  bool get _canEditDocument => _status != QuoteStatus.converted;
  bool get _canDeleteDocument =>
      _status == QuoteStatus.draft ||
      _status == QuoteStatus.rejected ||
      _status == QuoteStatus.expired;
  /// Vencida también se convierte: la fecha de vigencia es informativa, no un
  /// candado. Solo se exige que esté aprobada (o vencida) y sin venta previa.
  bool get _canConvertDocument =>
      _convertedSaleId == null &&
      (_status == QuoteStatus.approved || _status == QuoteStatus.expired);

  @override
  void initState() {
    super.initState();
    // El alto del campo de notas depende del foco.
    _notesFocus.addListener(() {
      if (mounted) setState(() {});
    });
    // Restaurar el borrador de una cotización nueva si el usuario lo dejó a
    // medias y navegó a otra sección. No aplica al editar una existente.
    if (!widget.isEditing) {
      final draft = ref.read(quotationDraftProvider);
      _items.addAll(draft.items);
      _clientId = draft.clientId;
      _clientName = draft.clientName;
      if (draft.validUntil != null) _validUntil = draft.validUntil!;
      if (draft.status != null) _status = draft.status!;
      _notesController.text = draft.notes;
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    _notesController.dispose();
    _notesFocus.dispose();
    super.dispose();
  }

  /// Guarda el borrador de la cotización NUEVA tras cada cambio (no en
  /// `dispose`, que no es confiable) para no perderlo al navegar. Al editar
  /// una existente no toca el borrador, y si ya se guardó tampoco
  /// (ver [_skipDraftPersist]).
  void _persistDraft() {
    if (widget.isEditing || _skipDraftPersist) return;
    final draft = QuotationDraft(
      items: List<QuoteDraftLine>.from(_items),
      clientId: _clientId,
      clientName: _clientName,
      validUntil: _validUntil,
      status: _status,
      notes: _notesController.text,
    );
    ref.read(quotationDraftProvider.notifier).state = draft;
    // Persistir también a localStorage (web) para sobrevivir recargas.
    saveQuotationDraftToStore(draft);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.isEditing && !_didBootstrap) {
      _didBootstrap = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadQuote());
    }
  }

  Future<void> _loadQuote() async {
    final quoteId = widget.quoteId;
    if (quoteId == null || quoteId.isEmpty) return;

    setState(() => _isBootstrapping = true);
    try {
      final detail = await ref.read(quotationDetailProvider(quoteId).future);
      final products = await ref.read(quotationProductsProvider.future);
      final productsById = {for (final p in products) p.id: p};

      if (!mounted) return;
      setState(() {
        _quoteCode = detail.code;
        _createdAt = detail.createdAt;
        _clientId = detail.clientId;
        // Sin cliente del catálogo, lo guardado en client_display_name es el
        // nombre manual — salvo el placeholder, que se trata como "sin nombre".
        _clientName = detail.clientId == null &&
                detail.clientName.trim().isNotEmpty &&
                detail.clientName.trim() != 'Cliente general'
            ? detail.clientName.trim()
            : null;
        _validUntil = detail.validUntil.toLocal();
        _status = detail.effectiveStatus == QuoteStatus.expired
            ? QuoteStatus.expired
            : detail.status;
        _convertedSaleId = detail.saleId;
        _notesController.text = detail.notes;
        _items
          ..clear()
          ..addAll(
            detail.items.map((item) {
              final product = productsById[item.productId] ??
                  QuoteCatalogProduct(
                    id: item.productId,
                    name: item.productName,
                    sku: item.productSku,
                    description: item.productDescription,
                    barcode: null,
                    price: item.unitPrice,
                    taxRate: item.taxRate,
                    stock: 0,
                    isActive: true,
                  );
              // Lo guardado viene en unidades base; la pantalla trabaja en
              // presentaciones ("2 Cajas").
              final uom = PackagingUom.fromDb(item.uom);
              final quantity = item.presentationQuantity;
              final precio = item.uomPrice ?? item.unitPrice;
              final gross = quantity * precio;
              final discountPct = gross > 0
                  ? QuotationsMath.round2(item.discountAmount / gross * 100)
                  : 0.0;
              return QuoteDraftLine(
                product: product,
                quantity: quantity,
                unitPrice: item.unitPrice,
                discountPct: discountPct,
                uom: uom,
                presentationPriceOverride: item.uomPrice,
                // El tipo de precio no se guarda: se deduce del precio, como
                // al editar una venta.
                priceTier: product.priceTierMatching(item.unitPrice),
              );
            }),
          );
      });
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No se pudo cargar la cotización: ${friendlyErrorMessage(error)}')),
      );
      context.pop();
    } finally {
      if (mounted) setState(() => _isBootstrapping = false);
    }
  }

  void _addItem(QuoteCatalogProduct product) {
    if (!_canEditDocument) return;
    setState(() {
      final index = _items.indexWhere((item) => item.product.id == product.id);
      if (index >= 0) {
        final current = _items[index];
        _items[index] = current.copyWith(quantity: current.quantity + 1);
      } else {
        _items.add(
          QuoteDraftLine(
            product: product,
            quantity: 1,
            // Igual que el POS: entra por la presentación mayor (la caja).
            uom: product.packaging.sellableUoms.first,
          ),
        );
      }
    });
    _persistDraft();
  }

  /// Cantidad escrita a mano. En cero o menos, la línea se quita.
  void _setQuantity(int index, double value) {
    if (!_canEditDocument) return;
    setState(() {
      if (value <= 0) {
        _items.removeAt(index);
      } else {
        _items[index] = _items[index].copyWith(quantity: value);
      }
    });
    _persistDraft();
  }

  void _removeLine(int index) {
    if (!_canEditDocument) return;
    setState(() => _items.removeAt(index));
    _persistDraft();
  }

  void _updatePrice(int index, double value) {
    if (!_canEditDocument) return;
    final precio = value < 0 ? 0.0 : value;
    setState(() {
      final line = _items[index];
      // En una línea con presentación, lo que se escribe es el precio de la
      // caja; en una suelta, el de la unidad base.
      _items[index] = line.isPresentation
          ? line.copyWith(presentationPriceOverride: precio)
          : line.copyWith(unitPrice: precio);
    });
    _persistDraft();
  }

  /// Cambia el tipo de precio de una línea (Detalle, Revendedor…): toma el
  /// precio del producto para ese tipo, igual que el carrito del POS.
  void _setLinePriceTier(int index, String tier) {
    if (!_canEditDocument) return;
    setState(() {
      final line = _items[index];
      _items[index] = line.copyWith(
        priceTier: tier,
        unitPrice: line.product.priceFor(tier),
        clearPresentationPrice: true,
      );
    });
    _persistDraft();
  }

  /// Cambia la presentación de una línea: vuelve a 1 y retoma el precio
  /// configurado para esa presentación.
  void _setLineUom(int index, PackagingUom uom) {
    if (!_canEditDocument) return;
    setState(() {
      _items[index] = _items[index].copyWith(
        uom: uom,
        quantity: 1,
        clearPresentationPrice: true,
      );
    });
    _persistDraft();
  }

  void _updateDiscount(int index, double value) {
    if (!_canEditDocument) return;
    final clamped = value.clamp(0.0, 100.0);
    setState(() {
      _items[index] = _items[index].copyWith(discountPct: clamped);
    });
    _persistDraft();
  }

  Future<void> _pickValidUntil() async {
    if (!_canEditDocument) return;

    final picked = await showDatePicker(
      context: context,
      initialDate: _validUntil,
      firstDate: DateTime.now(),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );

    if (picked != null) {
      setState(() {
        _validUntil = DateTime(
          picked.year,
          picked.month,
          picked.day,
          23,
          59,
          59,
        );
        if (_status == QuoteStatus.expired && _validUntil.isAfter(DateTime.now())) {
          _status = QuoteStatus.draft;
        }
      });
      _persistDraft();
    }
  }

  Future<void> _handleSave() async {
    if (_items.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Agrega al menos un producto.')),
      );
      return;
    }

    setState(() => _isSubmitting = true);

    try {
      final repository = ref.read(quotationsRepositoryProvider);
      final input = QuoteCreateInput(
        clientId: _clientId,
        clientName: _clientName,
        notes: _notesController.text,
        validUntil: _validUntil,
        status: _status,
        items: _items
            .map(
              (item) => QuoteCreateItem(
                productId: item.product.id,
                productName: item.product.name,
                productSku: item.product.sku,
                productDescription: item.product.description,
                // A la base va la cantidad en unidades base, igual que en las
                // ventas: así el inventario descuenta bien al convertir.
                quantity: item.baseQuantity,
                unitPrice: item.unitPrice,
                // La tasa que se cobra: 0 si el producto es exento.
                taxRate: item.product.effectiveTaxRate,
                priceIncludesTax: item.product.priceIncludesTax,
                discountAmount: item.discountAmount,
                uom: item.uom.dbValue,
                uomFactor: item.uomFactor,
                uomPrice: item.isPresentation ? item.presentationPrice : null,
                unitName: item.isPresentation ? item.unitName : null,
              ),
            )
            .toList(growable: false),
      );

      if (widget.isEditing) {
        await repository.updateQuote(widget.quoteId!, input);
        ref.invalidate(quotationDetailProvider(widget.quoteId!));
      } else {
        final createdId = await repository.createQuote(input);
        // La cotización quedó guardada: descartamos el borrador para que la
        // próxima "nueva" empiece en blanco y no lo re-guardamos en dispose.
        _skipDraftPersist = true;
        ref.read(quotationDraftProvider.notifier).state = const QuotationDraft();
        saveQuotationDraftToStore(const QuotationDraft());
        if (mounted) {
          context.go('/cotizaciones/$createdId');
        }
      }

      ref.invalidate(quotationsFoundationProvider);

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            widget.isEditing
                ? 'Cotización actualizada correctamente.'
                : 'Cotización guardada correctamente.',
          ),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Error al guardar la cotización: ${friendlyErrorMessage(error)}')),
      );
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  Future<void> _handleDelete() async {
    final quoteId = widget.quoteId;
    if (quoteId == null) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Eliminar cotización'),
        content: Text(
          '¿Eliminar ${_quoteCode ?? 'esta cotización'}? Solo se recomienda cuando sigue siendo borrador, perdida o expirada.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(backgroundColor: AppTokens.error),
            child: const Text('Eliminar'),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    try {
      await ref.read(quotationsRepositoryProvider).deleteQuote(quoteId);
      ref.invalidate(quotationsFoundationProvider);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Cotización eliminada.')),
      );
      context.go('/cotizaciones');
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No se pudo eliminar: ${friendlyErrorMessage(error)}')),
      );
    }
  }

  Future<void> _handleConvert() async {
    final quoteId = widget.quoteId;
    if (quoteId == null) return;

    final settings = ref.read(appSettingsProvider).valueOrNull;
    // El mismo comprobante por defecto que el POS.
    final defaultReceiptType = await ref
        .read(posDefaultReceiptTypeProvider.future)
        .catchError((_) => 'consumer_final');
    if (!mounted) return;
    final choice = await showConvertPaymentDialog(
      context,
      quoteCode: _quoteCode ?? 'la cotización',
      total: _total,
      // A crédito exige cliente del catálogo. Si el cliente se cambió y no se
      // guardó, el servidor valida contra lo guardado y lo explica.
      hasClient: _clientId != null,
      creditAllowed: settings?.creditAllowSales ?? true,
      defaultCreditDays: settings?.creditDefaultDays ?? 30,
      defaultReceiptType: defaultReceiptType,
    );

    if (choice == null || !mounted) return;

    try {
      final result = await ref
          .read(quotationsRepositoryProvider)
          .convertToSale(
            quoteId,
            paymentMethod: choice.paymentMethod,
            cashSessionId: ref.read(activeCashSessionIdProvider),
            asCredit: choice.asCredit,
            creditDueDays: choice.creditDueDays,
            receiptType: choice.receiptType,
          );
      ref.invalidate(quotationDetailProvider(quoteId));
      ref.invalidate(quotationsFoundationProvider);
      // Una venta a crédito aparece en Cuentas por cobrar.
      if (choice.asCredit) ref.invalidate(cobrosReceivablesProvider);
      if (!mounted) return;
      setState(() {
        _status = QuoteStatus.converted;
        _convertedSaleId = result.saleId;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(quoteConversionMessage(result.saleNumber, choice)),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No se pudo convertir: ${friendlyErrorMessage(error)}')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final productsAsync = ref.watch(quotationProductsProvider);
    final clientsAsync = ref.watch(quotationClientsProvider);
    final query = ref.watch(quotationsSearchProvider).trim().toLowerCase();
    final isMobile = ResponsiveLayout.isMobile(context);
    final padding = adaptivePadding(context);

    return Scaffold(
      backgroundColor: AppTokens.background,
      appBar: AppBar(
        title: Text(widget.isEditing ? 'Cotización' : 'Nueva cotización'),
        actions: [
          if (widget.isEditing && _canDeleteDocument)
            IconButton(
              onPressed: _isSubmitting ? null : _handleDelete,
              icon: const Icon(Icons.delete_outline_rounded),
              tooltip: 'Eliminar',
            ),
        ],
      ),
      body: _isBootstrapping
          ? const Center(child: CircularProgressIndicator())
          : Padding(
              padding: padding,
              child: ResponsiveLayout(
                mobile: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildHeader(context),
                    const SizedBox(height: AppTokens.s16),
                    _buildSearchBar(),
                    const SizedBox(height: AppTokens.s12),
                    Expanded(child: _buildProductGrid(productsAsync, query)),
                    const SizedBox(height: AppTokens.s12),
                    SizedBox(height: 420, child: _buildDetailsPanel(clientsAsync)),
                  ],
                ),
                desktop: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 5,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _buildHeader(context),
                          const SizedBox(height: AppTokens.s16),
                          _buildSearchBar(),
                          const SizedBox(height: AppTokens.s12),
                          Expanded(child: _buildProductGrid(productsAsync, query)),
                        ],
                      ),
                    ),
                    const SizedBox(width: AppTokens.s24),
                    Expanded(flex: 3, child: _buildDetailsPanel(clientsAsync)),
                  ],
                ),
              ),
            ),
      floatingActionButton: isMobile && _canEditDocument
          ? FloatingActionButton.extended(
              onPressed: _isSubmitting ? null : _handleSave,
              label: Text(widget.isEditing ? 'Guardar cambios' : 'Guardar'),
              icon: _isSubmitting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.save_rounded),
            )
          : null,
    );
  }

  Widget _buildHeader(BuildContext context) {
    final statusColor = switch (_status) {
      QuoteStatus.draft => AppTokens.brandBlueDark,
      QuoteStatus.sent => AppTokens.info,
      QuoteStatus.underReview => AppTokens.warning,
      QuoteStatus.approved => AppTokens.success,
      QuoteStatus.rejected => AppTokens.error,
      QuoteStatus.expired => AppTokens.textMuted,
      QuoteStatus.converted => AppTokens.success,
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: AppTokens.s12,
          runSpacing: AppTokens.s8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              widget.isEditing ? (_quoteCode ?? 'Cotización') : 'Nueva cotización',
              style: Theme.of(
                context,
              ).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800),
            ),
            Container(
              padding: const EdgeInsets.symmetric(
                horizontal: AppTokens.s10,
                vertical: AppTokens.s6,
              ),
              decoration: BoxDecoration(
                color: statusColor.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(AppTokens.radiusRound),
              ),
              child: Text(
                _status.label,
                style: TextStyle(
                  color: statusColor,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: AppTokens.s4),
        Text(
          widget.isEditing
              ? 'Consulta, edita, gestiona vigencia y convierte la cotización desde una sola pantalla.'
              : 'Prepara una propuesta comercial sin acoplarla al checkout de ventas.',
          style: Theme.of(
            context,
          ).textTheme.bodyMedium?.copyWith(color: AppTokens.textSecondary),
        ),
        if (_createdAt != null) ...[
          const SizedBox(height: AppTokens.s8),
          Text(
            'Creada el ${formatDate(_createdAt!)} · Vence ${formatDate(_validUntil)}',
            style: const TextStyle(
              color: AppTokens.textSecondary,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSearchBar() {
    return Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: AppTokens.s16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(AppTokens.radius),
        border: Border.all(color: AppTokens.cardBorder),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.search_rounded,
            color: AppTokens.textMuted,
            size: 20,
          ),
          const SizedBox(width: AppTokens.s12),
          Expanded(
            child: TextField(
              controller: _searchController,
              enabled: _canEditDocument,
              onChanged: (value) =>
                  ref.read(quotationsSearchProvider.notifier).state = value,
              decoration: const InputDecoration(
                hintText: 'Buscar producto...',
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                isDense: true,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProductGrid(
    AsyncValue<List<QuoteCatalogProduct>> productsAsync,
    String query,
  ) {
    return productsAsync.when(
      data: (products) {
        final filtered = products
            .where((product) {
              final matchesName = product.name.toLowerCase().contains(query);
              final matchesSku =
                  product.sku?.toLowerCase().contains(query) ?? false;
              final matchesBarcode =
                  product.barcode?.toLowerCase().contains(query) ?? false;
              return product.isActive &&
                  (query.isEmpty ||
                      matchesName ||
                      matchesSku ||
                      matchesBarcode);
            })
            .toList(growable: false);

        if (filtered.isEmpty) {
          return const Center(child: Text('No hay productos para cotizar.'));
        }

        return LayoutBuilder(
          builder: (context, constraints) {
            final columns = (constraints.maxWidth / 150).floor().clamp(2, 8);
            return GridView.builder(
              padding: const EdgeInsets.only(bottom: AppTokens.s12),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: columns,
                mainAxisSpacing: AppTokens.s12,
                crossAxisSpacing: AppTokens.s12,
                childAspectRatio: 0.88,
              ),
              itemCount: filtered.length,
              itemBuilder: (context, index) => _ProductCard(
                key: ValueKey(filtered[index].id),
                product: filtered[index],
                disabled: !_canEditDocument,
                onTap: () => _addItem(filtered[index]),
              ),
            );
          },
        );
      },
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (error, _) =>
          Center(child: Text('Error cargando productos: ${friendlyErrorMessage(error)}')),
    );
  }

  Widget _buildDetailsPanel(AsyncValue<List<QuoteClientOption>> clientsAsync) {
    final priceTypes =
        ref.watch(appSettingsProvider).valueOrNull?.salePriceTypes ?? const [];
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppTokens.radiusL),
        side: const BorderSide(color: AppTokens.cardBorder),
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(AppTokens.s16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Detalle comercial',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 16),
                ),
                const SizedBox(height: AppTokens.s12),
                clientsAsync.when(
                  data: (clients) => _ClientSearchField(
                    currentId: _clientId,
                    currentName: _clientName,
                    clients: clients,
                    enabled: _canEditDocument,
                    onChanged: (id, name) {
                      if (id == _clientId && name == _clientName) return;
                      setState(() {
                        _clientId = id;
                        _clientName = name;
                      });
                      _persistDraft();
                    },
                  ),
                  loading: () => const LinearProgressIndicator(),
                  error: (error, _) => Text('Error cargando clientes: ${friendlyErrorMessage(error)}'),
                ),
                const SizedBox(height: AppTokens.s12),
                // Estado y vigencia en la misma fila: son los dos datos
                // cortos de la cabecera y juntos ahorran una línea.
                Row(
                  children: [
                    Expanded(
                      child: DropdownButtonFormField<QuoteStatus>(
                        initialValue: _status,
                        isExpanded: true,
                        decoration: const InputDecoration(
                          labelText: 'Estado',
                          filled: true,
                          fillColor: AppTokens.secondary,
                          border: OutlineInputBorder(),
                        ),
                        items: quoteStatusOptions(_status)
                            .map(
                              (status) => DropdownMenuItem<QuoteStatus>(
                                value: status,
                                child: Text(status.label),
                              ),
                            )
                            .toList(growable: false),
                        onChanged: _canEditDocument
                            ? (value) {
                                if (value != null) {
                                  setState(() => _status = value);
                                  _persistDraft();
                                }
                              }
                            : null,
                      ),
                    ),
                    const SizedBox(width: AppTokens.s12),
                    Expanded(
                      // Con la misma cara del campo de al lado, no un botón
                      // suelto de otra altura.
                      child: InkWell(
                        onTap: _canEditDocument ? _pickValidUntil : null,
                        borderRadius: BorderRadius.circular(AppTokens.radius),
                        child: InputDecorator(
                          decoration: InputDecoration(
                            labelText: 'Vigencia',
                            filled: true,
                            fillColor: AppTokens.secondary,
                            border: const OutlineInputBorder(),
                            suffixIcon: Icon(
                              Icons.event_available_outlined,
                              size: 18,
                              color: _canEditDocument
                                  ? AppTokens.textSecondary
                                  : AppTokens.textMuted,
                            ),
                          ),
                          child: Text(
                            formatDate(_validUntil),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                if (_validUntil.isBefore(DateTime.now())) ...[
                  const SizedBox(height: AppTokens.s10),
                  const Text(
                    'Esta cotización ya está vencida. Igual se puede convertir '
                    'a venta; para editarla y guardarla, adelanta la fecha de '
                    'vigencia.',
                    style: TextStyle(
                      color: AppTokens.warning,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: _items.isEmpty
                ? const Center(
                    child: Text(
                      'No hay líneas todavía.',
                      style: TextStyle(color: AppTokens.textMuted),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.all(AppTokens.s12),
                    itemCount: _items.length,
                    itemBuilder: (context, index) => _QuoteLineTile(
                      key: ValueKey(_items[index].product.id),
                      item: _items[index],
                      priceTypes: priceTypes,
                      readOnly: !_canEditDocument,
                      onPriceTierChanged: (tier) =>
                          _setLinePriceTier(index, tier),
                      onQuantityChanged: (value) =>
                          _setQuantity(index, value),
                      onRemove: () => _removeLine(index),
                      onPriceChanged: (value) => _updatePrice(index, value),
                      onUomChanged: (uom) => _setLineUom(index, uom),
                      onDiscountChanged: (value) =>
                          _updateDiscount(index, value),
                    ),
                  ),
          ),
          Padding(
            padding: const EdgeInsets.all(AppTokens.s16),
            child: TextField(
              controller: _notesController,
              focusNode: _notesFocus,
              enabled: _canEditDocument,
              // Una sola línea en reposo; al tocarla crece hasta cuatro.
              minLines: 1,
              maxLines: _notesFocus.hasFocus ? 4 : 1,
              onChanged: (_) => _persistDraft(),
              decoration: InputDecoration(
                hintText: _notesFocus.hasFocus
                    ? 'Notas comerciales, condiciones o alcance...'
                    : 'Notas…',
                isDense: true,
                filled: true,
                fillColor: AppTokens.secondary,
                border: const OutlineInputBorder(),
                suffixIcon: _notesFocus.hasFocus
                    ? null
                    : const Icon(
                        Icons.notes_outlined,
                        size: 18,
                        color: AppTokens.textSecondary,
                      ),
              ),
            ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.all(AppTokens.s20),
            child: Column(
              children: [
                _totalLine('Subtotal', money(_subtotal)),
                const SizedBox(height: AppTokens.s4),
                _totalLine('Impuestos', money(_tax)),
                const SizedBox(height: AppTokens.s12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'Total',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    Text(
                      money(_total),
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w900,
                        color: AppTokens.brandBlueDark,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppTokens.s16),
                if (widget.isEditing) ...[
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _canConvertDocument ? _handleConvert : null,
                          icon: const Icon(Icons.shopping_cart_checkout_rounded),
                          label: const Text('Convertir a venta'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppTokens.s12),
                ],
                if (!ResponsiveLayout.isMobile(context))
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => context.pop(),
                          child: const Text('Cerrar'),
                        ),
                      ),
                      const SizedBox(width: AppTokens.s12),
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: _canEditDocument && !_isSubmitting
                              ? _handleSave
                              : null,
                          icon: _isSubmitting
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(Icons.save_rounded, size: 18),
                          label: Text(
                            widget.isEditing ? 'Guardar cambios' : 'Guardar',
                          ),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _totalLine(String label, String value) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          label,
          style: const TextStyle(
            color: AppTokens.textSecondary,
            fontSize: 13,
            fontWeight: FontWeight.w500,
          ),
        ),
        Text(
          value,
          style: const TextStyle(
            color: AppTokens.textPrimary,
            fontSize: 13,
            fontWeight: FontWeight.w700,
          ),
        ),
      ],
    );
  }
}

class _ProductCard extends StatelessWidget {
  const _ProductCard({
    super.key,
    required this.product,
    required this.onTap,
    required this.disabled,
  });

  final QuoteCatalogProduct product;
  final VoidCallback onTap;
  final bool disabled;

  @override
  Widget build(BuildContext context) {
    final initial = product.name.isEmpty ? '?' : product.name[0].toUpperCase();

    return InkWell(
      onTap: disabled ? null : onTap,
      borderRadius: BorderRadius.circular(AppTokens.radiusL),
      child: Opacity(
        opacity: disabled ? 0.55 : 1,
        child: Container(
          padding: const EdgeInsets.all(AppTokens.s12),
          decoration: BoxDecoration(
            color: Colors.white,
            border: Border.all(color: AppTokens.cardBorder),
            borderRadius: BorderRadius.circular(AppTokens.radiusL),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: AppTokens.secondary,
                  borderRadius: BorderRadius.circular(AppTokens.radius),
                ),
                child: Center(
                  child: Text(
                    initial,
                    style: const TextStyle(
                      color: AppTokens.brandBlueDark,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: AppTokens.s10),
              Text(
                product.name,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: AppTokens.textPrimary,
                ),
              ),
              const SizedBox(height: AppTokens.s6),
              Text(
                money(product.price),
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: AppTokens.brandBlueDark,
                ),
              ),
              const SizedBox(height: AppTokens.s4),
              Text(
                'Stock ${qty(product.stock)}',
                style: const TextStyle(
                  fontSize: 11,
                  color: AppTokens.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Línea de cotización con el mismo estilo del carrito de facturación:
/// tarjeta con nombre + campos Precio (editable) · Cantidad (+/-) ·
/// Descuento % (editable) · Total (calculado).
/// Selector de presentación de la línea: la caja (con lo que trae y su
/// precio) o suelto. Mismo criterio que el chip del punto de venta.
class _PresentationChip extends StatelessWidget {
  const _PresentationChip({
    required this.item,
    required this.readOnly,
    required this.onChanged,
  });

  final QuoteDraftLine item;
  final bool readOnly;
  final ValueChanged<PackagingUom> onChanged;

  @override
  Widget build(BuildContext context) {
    final packaging = item.product.packaging;

    String describe(PackagingUom uom) {
      final label = packaging.labelFor(uom);
      if (uom == PackagingUom.unit) return label;
      final units = packaging.factorFor(uom);
      final n = units == units.roundToDouble()
          ? units.toInt().toString()
          : units.toString();
      return '$label · $n u';
    }

    final chip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: AppTokens.card,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: AppTokens.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            Icons.inventory_2_outlined,
            size: 13,
            color: AppTokens.textSecondary,
          ),
          const SizedBox(width: 5),
          Text(
            describe(item.uom),
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: AppTokens.textPrimary,
            ),
          ),
          if (!readOnly)
            const Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 14,
              color: AppTokens.textSecondary,
            ),
        ],
      ),
    );

    if (readOnly) return chip;

    return PopupMenuButton<PackagingUom>(
      tooltip: 'Presentación',
      position: PopupMenuPosition.under,
      constraints: const BoxConstraints(minWidth: 220),
      itemBuilder: (_) => [
        for (final uom in packaging.sellableUoms)
          PopupMenuItem<PackagingUom>(
            value: uom,
            height: 40,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  describe(uom),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: uom == item.uom
                        ? FontWeight.w700
                        : FontWeight.w500,
                  ),
                ),
                const SizedBox(width: 12),
                Text(
                  money(
                    packaging.priceFor(uom, item.unitPrice, tier: item.priceTier),
                  ),
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: AppTokens.primary,
                  ),
                ),
              ],
            ),
          ),
      ],
      onSelected: onChanged,
      child: chip,
    );
  }
}

/// Tipo de precio de la línea (Detalle, Revendedor…, o "Personalizado" si el
/// precio se escribió a mano). Mismo criterio que el chip del punto de venta.
class _PriceTypeChip extends StatelessWidget {
  const _PriceTypeChip({
    required this.options,
    required this.selected,
    required this.label,
    required this.readOnly,
    required this.onChanged,
  });

  final List<PriceTypeOption> options;
  final String selected;
  final String label;
  final bool readOnly;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final chip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: AppTokens.card,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: AppTokens.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            Icons.sell_outlined,
            size: 13,
            color: AppTokens.textSecondary,
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: AppTokens.textPrimary,
            ),
          ),
          if (!readOnly)
            const Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 14,
              color: AppTokens.textSecondary,
            ),
        ],
      ),
    );

    if (readOnly) return chip;

    return PopupMenuButton<String>(
      tooltip: 'Tipo de precio',
      position: PopupMenuPosition.under,
      constraints: const BoxConstraints(minWidth: 220),
      itemBuilder: (_) => [
        for (final o in options)
          PopupMenuItem<String>(
            value: o.key,
            height: 40,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(
                  child: Text(
                    o.label,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: o.key == selected
                          ? FontWeight.w700
                          : FontWeight.w500,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Text(
                  money(o.price),
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: AppTokens.primary,
                  ),
                ),
              ],
            ),
          ),
      ],
      onSelected: onChanged,
      child: chip,
    );
  }
}

class _QuoteLineTile extends StatefulWidget {
  const _QuoteLineTile({
    super.key,
    required this.item,
    required this.priceTypes,
    required this.onPriceTierChanged,
    required this.onQuantityChanged,
    required this.onRemove,
    required this.onPriceChanged,
    required this.onDiscountChanged,
    required this.onUomChanged,
    required this.readOnly,
  });

  final QuoteDraftLine item;

  /// `app_settings.sale_price_types`: nombres de los tipos de precio.
  final List<dynamic> priceTypes;
  final ValueChanged<String> onPriceTierChanged;
  final ValueChanged<double> onQuantityChanged;
  final VoidCallback onRemove;
  final ValueChanged<double> onPriceChanged;
  final ValueChanged<double> onDiscountChanged;
  final ValueChanged<PackagingUom> onUomChanged;
  final bool readOnly;

  @override
  State<_QuoteLineTile> createState() => _QuoteLineTileState();
}

/// Misma cara que la línea del carrito del punto de venta: nombre, chip de
/// presentación y cuatro campos (precio, cantidad, descuento y total). Antes
/// la cantidad iba con botones −/+ que se salían de la fila.
class _QuoteLineTileState extends State<_QuoteLineTile> {
  late final TextEditingController _priceCtrl;
  late final TextEditingController _qtyCtrl;
  late final TextEditingController _discountCtrl;

  @override
  void initState() {
    super.initState();
    _priceCtrl = TextEditingController(
      text: _fmt(widget.item.presentationPrice),
    );
    _qtyCtrl = TextEditingController(text: _fmt(widget.item.quantity));
    _discountCtrl = TextEditingController(text: _fmt(widget.item.discountPct));
  }

  @override
  void didUpdateWidget(covariant _QuoteLineTile old) {
    super.didUpdateWidget(old);
    if (old.item.presentationPrice != widget.item.presentationPrice) {
      _priceCtrl.text = _fmt(widget.item.presentationPrice);
    }
    if (old.item.quantity != widget.item.quantity) {
      _qtyCtrl.text = _fmt(widget.item.quantity);
    }
    if (old.item.discountPct != widget.item.discountPct) {
      _discountCtrl.text = _fmt(widget.item.discountPct);
    }
  }

  @override
  void dispose() {
    _priceCtrl.dispose();
    _qtyCtrl.dispose();
    _discountCtrl.dispose();
    super.dispose();
  }

  static String _fmt(double v) =>
      v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(2);

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final packaging = item.product.packaging;
    final sku = item.product.sku;
    // Tipos de precio de la línea, como en el carrito del POS. En una línea de
    // caja cada tipo muestra lo que costaría la caja con ese tipo.
    final priceOptions = [
      for (final o
          in priceTypeOptionsFor(item.product.priceFor, widget.priceTypes))
        PriceTypeOption(
          key: o.key,
          label: o.label,
          price: packaging.priceFor(item.uom, o.price, tier: o.key),
        ),
    ];

    return Container(
      margin: const EdgeInsets.only(bottom: AppTokens.s8),
      padding: const EdgeInsets.all(AppTokens.s10),
      decoration: BoxDecoration(
        color: AppTokens.secondary,
        borderRadius: BorderRadius.circular(AppTokens.radius),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ── Nombre y botón de quitar ──
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.product.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 13,
                        color: AppTokens.textPrimary,
                      ),
                    ),
                    Text(
                      [
                        // La existencia solo si el producto vino del catálogo.
                        if (item.product.stock > 0)
                          'Inventario: ${packaging.hasPacks ? packaging.describeStock(item.product.stock) : qty(item.product.stock)}',
                        if (sku != null && sku.isNotEmpty) 'SKU: $sku',
                        'ITBIS ${item.product.taxRate.toStringAsFixed(0)}%',
                      ].join('  ·  '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 10,
                        color: AppTokens.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              if (!widget.readOnly)
                IconButton(
                  onPressed: widget.onRemove,
                  icon: const Icon(
                    Icons.close_rounded,
                    size: 18,
                    color: AppTokens.error,
                  ),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                ),
            ],
          ),
          if (priceOptions.length > 1 || packaging.hasPacks) ...[
            const SizedBox(height: AppTokens.s8),
            Wrap(
              spacing: AppTokens.s8,
              runSpacing: AppTokens.s8,
              children: [
                if (priceOptions.length > 1)
                  _PriceTypeChip(
                    options: priceOptions,
                    selected: item.priceTier,
                    label: item.isCustomPrice
                        ? 'Personalizado'
                        : priceTierLabel(item.priceTier, widget.priceTypes),
                    readOnly: widget.readOnly,
                    onChanged: widget.onPriceTierChanged,
                  ),
                if (packaging.hasPacks)
                  _PresentationChip(
                    item: item,
                    readOnly: widget.readOnly,
                    onChanged: widget.onUomChanged,
                  ),
              ],
            ),
          ],
          const SizedBox(height: AppTokens.s8),
          // ── Precio, cantidad, descuento y total ──
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: _MiniField(
                  label: item.isPresentation
                      ? 'Precio ${item.unitName.toLowerCase()}'
                      : 'Precio',
                  controller: _priceCtrl,
                  enabled: !widget.readOnly,
                  suffix: r'$',
                  onCommit: (raw) => widget.onPriceChanged(
                    double.tryParse(raw) ?? item.presentationPrice,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _MiniField(
                  // "Cajas" cuando la línea va por presentación.
                  label: item.isPresentation
                      ? pluralLabel(item.unitName, 2)
                      : 'Cantidad',
                  controller: _qtyCtrl,
                  enabled: !widget.readOnly,
                  onCommit: (raw) => widget.onQuantityChanged(
                    double.tryParse(raw) ?? item.quantity,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _MiniField(
                  label: 'Descuento',
                  controller: _discountCtrl,
                  enabled: !widget.readOnly,
                  suffix: '%',
                  onCommit: (raw) => widget.onDiscountChanged(
                    double.tryParse(raw) ?? item.discountPct,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const _MiniLabel('Total'),
                    const SizedBox(height: 4),
                    SizedBox(
                      height: 36,
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: Text(
                          money(item.lineTotal),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 13,
                            color: AppTokens.brandBlueDark,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _MiniLabel extends StatelessWidget {
  const _MiniLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: const TextStyle(
        fontSize: 10,
        color: AppTokens.textSecondary,
        fontWeight: FontWeight.w600,
      ),
    );
  }
}

/// Mini-campo numérico con etiqueta que confirma su valor al perder el foco o
/// al presionar enter (mismo comportamiento que el carrito de ventas).
class _MiniField extends StatefulWidget {
  const _MiniField({
    required this.label,
    required this.controller,
    required this.onCommit,
    this.enabled = true,
    this.suffix,
  });

  final String label;
  final TextEditingController controller;
  final ValueChanged<String> onCommit;
  final bool enabled;

  /// "$" o "%" al final del campo, igual que en el carrito.
  final String? suffix;

  @override
  State<_MiniField> createState() => _MiniFieldState();
}

class _MiniFieldState extends State<_MiniField> {
  late final FocusNode _node;

  @override
  void initState() {
    super.initState();
    _node = FocusNode()..addListener(_onFocusChange);
  }

  void _onFocusChange() {
    if (!_node.hasFocus) widget.onCommit(widget.controller.text);
  }

  @override
  void dispose() {
    _node.removeListener(_onFocusChange);
    _node.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _MiniLabel(widget.label),
        const SizedBox(height: 4),
        SizedBox(
          height: 36,
          child: TextField(
            controller: widget.controller,
            focusNode: _node,
            enabled: widget.enabled,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            textAlign: TextAlign.right,
            style: const TextStyle(fontSize: 13),
            decoration: InputDecoration(
              isDense: true,
              filled: true,
              fillColor: Colors.white,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 8,
                vertical: 8,
              ),
              suffixText: widget.suffix,
              suffixStyle: const TextStyle(
                fontSize: 11,
                color: AppTokens.textSecondary,
              ),
              border: const OutlineInputBorder(),
              enabledBorder: const OutlineInputBorder(
                borderSide: BorderSide(color: AppTokens.cardBorder),
              ),
            ),
            onSubmitted: widget.onCommit,
          ),
        ),
      ],
    );
  }
}


class _QuoteClientPick {
  const _QuoteClientPick({required this.id, required this.label});
  final String? id;
  final String label;
}

/// Campo de cliente ESCRIBIBLE. Al enfocar muestra el catálogo completo y al
/// escribir filtra por nombre, pero —a diferencia de un selector— acepta texto
/// libre: si lo escrito no corresponde a ningún cliente del catálogo, queda
/// como nombre manual de la cotización (`quotations.client_display_name`) sin
/// crear ninguna ficha de cliente.
///
/// Reporta las dos cosas: [onChanged] recibe el id del cliente del catálogo
/// (null si el nombre es manual) y el nombre a mostrar (null = "Cliente
/// general").
class _ClientSearchField extends StatefulWidget {
  const _ClientSearchField({
    required this.currentId,
    required this.currentName,
    required this.clients,
    required this.onChanged,
    required this.enabled,
  });

  final String? currentId;
  final String? currentName;
  final List<QuoteClientOption> clients;
  final void Function(String? id, String? name) onChanged;
  final bool enabled;

  @override
  State<_ClientSearchField> createState() => _ClientSearchFieldState();
}

class _ClientSearchFieldState extends State<_ClientSearchField> {
  static const _generalLabel = 'Cliente general';

  final _textController = TextEditingController();
  final _focusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    _textController.text = _currentLabel();
  }

  @override
  void didUpdateWidget(_ClientSearchField old) {
    super.didUpdateWidget(old);
    // Solo re-sincronizamos si el cambio vino de afuera (cargar la cotización
    // del servidor, por ejemplo). Mientras el usuario escribe no le tocamos
    // el texto.
    final changed = old.currentId != widget.currentId ||
        old.currentName != widget.currentName;
    if (changed && !_focusNode.hasFocus) {
      _textController.text = _currentLabel();
    }
  }

  @override
  void dispose() {
    _textController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// Texto que corresponde al estado actual: nombre del cliente del catálogo,
  /// nombre manual, o el placeholder general.
  String _currentLabel() {
    final id = widget.currentId;
    if (id != null) {
      for (final c in widget.clients) {
        if (c.id == id) return c.fullName;
      }
    }
    final manual = widget.currentName?.trim();
    if (manual != null && manual.isNotEmpty) return manual;
    return _generalLabel;
  }

  /// Traduce lo escrito a (id, nombre). Si coincide exactamente con un cliente
  /// del catálogo se enlaza a su ficha; si no, queda como nombre manual.
  void _commitTyped(String raw) {
    final text = raw.trim();
    if (text.isEmpty || text == _generalLabel) {
      widget.onChanged(null, null);
      return;
    }
    for (final c in widget.clients) {
      if (c.fullName.trim().toLowerCase() == text.toLowerCase()) {
        widget.onChanged(c.id, c.fullName);
        return;
      }
    }
    widget.onChanged(null, text);
  }

  @override
  Widget build(BuildContext context) {
    return RawAutocomplete<_QuoteClientPick>(
      textEditingController: _textController,
      focusNode: _focusNode,
      displayStringForOption: (o) => o.label,
      optionsBuilder: (value) {
        if (!widget.enabled) return const Iterable<_QuoteClientPick>.empty();
        final all = <_QuoteClientPick>[
          const _QuoteClientPick(id: null, label: _generalLabel),
          for (final c in widget.clients)
            _QuoteClientPick(id: c.id, label: c.fullName),
        ];
        final q = value.text.trim().toLowerCase();
        if (q.isEmpty || q == _currentLabel().toLowerCase()) return all;
        return all.where((o) => o.label.toLowerCase().contains(q));
      },
      onSelected: (o) {
        widget.onChanged(o.id, o.id == null ? null : o.label);
        _textController.text = o.label;
        _focusNode.unfocus();
      },
      fieldViewBuilder: (context, controller, focusNode, onSubmitted) {
        return Focus(
          // Al salir del campo, lo escrito se toma como nombre manual. Sin
          // esto el texto libre se perdía al hacer clic afuera.
          onFocusChange: (hasFocus) {
            if (!hasFocus) _commitTyped(controller.text);
          },
          child: TextField(
            controller: controller,
            focusNode: focusNode,
            enabled: widget.enabled,
            style: const TextStyle(fontSize: 14),
            textCapitalization: TextCapitalization.words,
            onChanged: _commitTyped,
            onSubmitted: (value) {
              _commitTyped(value);
              onSubmitted();
            },
            onTap: () => controller.selection = TextSelection(
              baseOffset: 0,
              extentOffset: controller.text.length,
            ),
            decoration: InputDecoration(
              labelText: 'Cliente',
              helperText: 'Elige uno del catálogo o escribe el nombre',
              helperMaxLines: 2,
              filled: true,
              fillColor: AppTokens.secondary,
              border: const OutlineInputBorder(),
              prefixIcon: const Icon(Icons.person_search_rounded, size: 20),
              suffixIcon: (widget.currentId != null ||
                      (widget.currentName ?? '').trim().isNotEmpty)
                  ? IconButton(
                      icon: const Icon(Icons.close, size: 18),
                      tooltip: 'Volver a Cliente general',
                      onPressed: widget.enabled
                          ? () {
                              widget.onChanged(null, null);
                              _textController.text = _generalLabel;
                              _focusNode.unfocus();
                            }
                          : null,
                    )
                  : const Icon(Icons.arrow_drop_down),
            ),
          ),
        );
      },
      optionsViewBuilder: (context, onSelected, options) {
        return Align(
          alignment: Alignment.topLeft,
          child: Material(
            elevation: 4,
            borderRadius: BorderRadius.circular(8),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 280, maxWidth: 420),
              child: ListView.builder(
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                itemCount: options.length,
                itemBuilder: (ctx, i) {
                  final o = options.elementAt(i);
                  final selected = o.id == widget.currentId;
                  return ListTile(
                    dense: true,
                    visualDensity: VisualDensity.compact,
                    selected: selected,
                    selectedTileColor: const Color(0xFFEFF6FF),
                    leading: Icon(
                      o.id == null
                          ? Icons.person_outline
                          : Icons.person_rounded,
                      size: 18,
                    ),
                    title: Text(o.label, style: const TextStyle(fontSize: 13)),
                    onTap: () => onSelected(o),
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }
}
