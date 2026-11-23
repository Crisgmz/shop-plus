import 'package:flutter_app/features/quotations/data/quotations_models.dart';
import 'package:flutter_app/shared/packaging/product_packaging.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // Detalle 175; Revendedor (tier_1) 160. Caja de 20 con precio por tipo.
  QuoteCatalogProduct vaso() => QuoteCatalogProduct.fromMap({
        'id': 'sp001',
        'name': 'VASO PET 9 OZ',
        'price': 175,
        'tax_rate': 18,
        'stock': 1300,
        'is_active': true,
        'price_tier_1': 160,
        'units_per_pack': 20,
        'unit_label': 'Paquete',
        'pack_label': 'Caja',
        'pack_price': 2639.83,
        'metadata': {
          'pack_tier_prices': {'tier_1': 2400},
        },
      });

  group('tipo de precio en la línea de cotización', () {
    test('sin tipo elegido cotiza el Detalle', () {
      final line = QuoteDraftLine(product: vaso(), quantity: 1);
      expect(line.priceTier, 'retail');
      expect(line.unitPrice, 175);
      expect(line.isCustomPrice, isFalse);
    });

    test('Revendedor toma su precio, suelto y por caja', () {
      final suelto = QuoteDraftLine(
        product: vaso(),
        quantity: 1,
        priceTier: 'tier_1',
      );
      expect(suelto.presentationPrice, 160);
      expect(suelto.isCustomPrice, isFalse);

      final caja = QuoteDraftLine(
        product: vaso(),
        quantity: 1,
        uom: PackagingUom.pack,
        priceTier: 'tier_1',
      );
      expect(caja.presentationPrice, 2400);
      expect(caja.isCustomPrice, isFalse);
    });

    test('precio escrito a mano queda como Personalizado', () {
      final line = QuoteDraftLine(product: vaso(), quantity: 1)
          .copyWith(unitPrice: 150);
      expect(line.isCustomPrice, isTrue);

      final caja = QuoteDraftLine(
        product: vaso(),
        quantity: 1,
        uom: PackagingUom.pack,
      ).copyWith(presentationPriceOverride: 2500);
      expect(caja.isCustomPrice, isTrue);
    });

    test('al abrir una cotización el tipo se deduce del precio', () {
      final p = vaso();
      expect(p.priceTierMatching(175), 'retail');
      expect(p.priceTierMatching(160), 'tier_1');
      expect(p.priceTierMatching(150), 'retail');
    });

    test('caja guardada con su precio de Revendedor no sale Personalizado', () {
      final p = vaso();
      // Así la reconstruye la pantalla: precio de caja guardado como override.
      final line = QuoteDraftLine(
        product: p,
        quantity: 2,
        unitPrice: 160,
        uom: PackagingUom.pack,
        presentationPriceOverride: 2400,
        priceTier: p.priceTierMatching(160),
      );
      expect(line.priceTier, 'tier_1');
      expect(line.isCustomPrice, isFalse);
    });
  });
}
