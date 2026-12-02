import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/utils/conteo_pdf.dart';
import 'package:frontend/data/models/conteo_model.dart';

void main() {
  test(
    'buildConteoPdf produces a real PDF with saved context and long notes',
    () async {
      final conteo = ConteoModel.fromJson({
        'id': 'registro-001',
        'fecha_hora_inicio': '2026-11-05T14:30:00Z',
        'fecha_hora_fin': '2026-11-05T14:38:00Z',
        'cantidad_detectada': 27,
        'cantidad_esperada': 30,
        'diferencia': -3,
        'estado_conteo': 'finalizado',
        'origen': 'lora',
        'resumen': 'Conteo guardado en el historial.',
        'observaciones': List.filled(
          50,
          'Se observaron animales junto al portón. Revisar el paso antes del siguiente conteo.',
        ).join(' '),
        'nombre_finca': 'Finca Cañada',
        'nombre_predio': 'Potrero Ñandú',
        'predio_id': 'predio-001',
        'municipio': 'San José',
        'superficie_ha': 12.5,
        'uso': 'Pastoreo',
        'ubicacion': {'latitud': -16.5, 'longitud': -68.1},
        'operador_nombre': 'Ángela Pérez',
        'tropas_incluidas': ['tropa-a', 'tropa-b'],
        'lugar_paso': 'Portón norte',
        'proof': 'NEVER_PRINT_PROOF',
      });
      final bytes = await buildConteoPdf(conteo);
      expect(bytes.length, greaterThan(1000));
      expect(ascii.decode(bytes.take(5).toList()), '%PDF-');
      expect(
        ascii.decode(
          bytes.skip(bytes.length - 10).toList(),
          allowInvalid: true,
        ),
        contains('%%EOF'),
      );
      await File('/tmp/bovisense-conteo-qa.pdf').writeAsBytes(bytes);
    },
  );

  test('legacy counts without context or timestamps still export', () async {
    final bytes = await buildConteoPdf(
      const ConteoModel(
        id: 'legacy',
        cantidadDetectada: 7,
        cantidadEsperada: 9,
        diferencia: -2,
        estadoConteo: 'finalizado',
        origen: 'lora',
        resumen: '',
      ),
    );
    expect(bytes.length, greaterThan(1000));
    expect(ascii.decode(bytes.take(5).toList()), '%PDF-');
  });
}
