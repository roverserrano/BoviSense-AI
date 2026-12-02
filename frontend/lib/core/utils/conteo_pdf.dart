import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../../data/models/conteo_model.dart';
import 'formatters.dart';

/// Export a saved history record. This report is informational and cannot
/// certify animal identity, absence of duplicates, or an official inventory.
Future<void> exportConteoPdf(ConteoModel conteo) async {
  final safeId = conteo.id.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
  await Printing.sharePdf(
    bytes: await buildConteoPdf(conteo),
    filename: 'conteo_${safeId.isEmpty ? 'historial' : safeId}.pdf',
  );
}

/// Build actual PDF bytes without invoking printing, sharing, or network APIs.
Future<Uint8List> buildConteoPdf(ConteoModel conteo) async {
  final document = pw.Document(
    title: 'BoviSense - Registro de conteo',
    author: 'BoviSense',
    creator: 'BoviSense',
  );
  final context = conteo.contexto;
  final includedNames = conteo.tropasIncluidasNombres
      .map((item) => item.nombre)
      .where((name) => name.trim().isNotEmpty)
      .join(', ');
  final rows = <List<String>>[
    ['Registro', conteo.id],
    if (conteo.resultadoAutenticado) ['Resultado autenticado', 'Sí'],
    ['Estado de la sesión', conteo.estadoSesionLabel],
    [
      'Guardado',
      conteo.fechaGuardado == null
          ? 'Registro histórico'
          : formatDateTime(conteo.fechaGuardado),
    ],
    ['Inicio', formatDateTime(conteo.fechaHoraInicio)],
    ['Fin', formatDateTime(conteo.fechaHoraFin)],
    [
      'Duración',
      conteo.duracionSegundos != null
          ? formatDuration(conteo.duracionSegundos)
          : formatDurationBetween(conteo.fechaHoraInicio, conteo.fechaHoraFin),
    ],
    ['Origen', conteo.origen],
    ['Cantidad detectada', '${conteo.cantidadDetectada}'],
    ['Cantidad declarada', '${conteo.cantidadEsperada}'],
    ['Diferencia', formatSignedInt(conteo.diferencia)],
  ];

  // Use only the snapshot saved alongside the count; never substitute the
  // farm's present-day settings for historical context.
  const contextFields = {
    'nombre_finca': 'Finca',
    'nombre_predio': 'Predio',
    'predio_id': 'Identificador del predio',
    'municipio': 'Municipio',
    'superficie_ha': 'Superficie (ha)',
    'uso': 'Uso del predio',
    'ubicacion': 'Ubicación',
    'operador_nombre': 'Operador',
    'tropa_id': 'Identificador de tropa',
    'tropa_nombre': 'Tropa',
    'tropa_tipo': 'Tipo de tropa',
    'observaciones_iniciales': 'Observación inicial',
    'tropas_incluidas': 'Identificadores de tropas incluidas',
    'lugar_paso': 'Lugar de paso',
  };
  final contextRows = <List<String>>[
    for (final field in contextFields.entries)
      if (context[field.key] != null &&
          _value(context[field.key]).trim().isNotEmpty)
        [
          field.value,
          field.key == 'tropa_tipo'
              ? conteo.tropaTipoLabel
              : _value(context[field.key]),
        ],
    if (includedNames.isNotEmpty) ['Tropas incluidas', includedNames],
  ];
  final base = pw.Font.helvetica();
  final bold = pw.Font.helveticaBold();
  document.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.all(36),
      theme: pw.ThemeData.withFont(base: base, bold: bold),
      footer: (context) => pw.Padding(
        padding: const pw.EdgeInsets.only(top: 12),
        child: pw.Text(
          'Registro informativo - Página ${context.pageNumber} de ${context.pagesCount}',
          style: const pw.TextStyle(fontSize: 9),
        ),
      ),
      build: (context) => [
        pw.Text(
          'BoviSense',
          style: pw.TextStyle(fontSize: 24, fontWeight: pw.FontWeight.bold),
        ),
        pw.SizedBox(height: 8),
        pw.Text(
          'Registro de conteo del historial',
          style: const pw.TextStyle(fontSize: 16),
        ),
        pw.SizedBox(height: 8),
        pw.Text(
          'Exportado: ${formatDateTime(DateTime.now())}',
          style: const pw.TextStyle(fontSize: 10),
        ),
        pw.SizedBox(height: 20),
        _table(rows),
        pw.SizedBox(height: 20),
        pw.Text(
          'Contexto guardado',
          style: pw.TextStyle(fontWeight: pw.FontWeight.bold),
        ),
        pw.SizedBox(height: 8),
        if (contextRows.isEmpty)
          pw.Text('Este registro no contiene datos de contexto del predio.')
        else
          _table(contextRows),
        if (conteo.resumen.trim().isNotEmpty) ...[
          pw.SizedBox(height: 20),
          pw.Text(
            'Resumen',
            style: pw.TextStyle(fontWeight: pw.FontWeight.bold),
          ),
          pw.SizedBox(height: 8),
          ..._paragraphs(conteo.resumen),
        ],
        pw.SizedBox(height: 20),
        pw.Text(
          'Observaciones',
          style: pw.TextStyle(fontWeight: pw.FontWeight.bold),
        ),
        pw.SizedBox(height: 8),
        ..._paragraphs(
          conteo.observaciones.trim().isEmpty
              ? 'Sin observaciones.'
              : conteo.observaciones,
        ),
        pw.SizedBox(height: 24),
        pw.Text(
          'Este PDF reproduce los datos del historial de la aplicación. '
          'Es un registro informativo; no constituye un certificado oficial ni acredita '
          'la identidad individual de los animales o la ausencia de conteos duplicados.',
          style: const pw.TextStyle(fontSize: 10),
        ),
      ],
    ),
  );
  return document.save();
}

pw.Widget _table(List<List<String>> rows) => pw.TableHelper.fromTextArray(
  data: rows.map((row) => row.map(_pdfText).toList()).toList(),
  headerCount: 0,
  cellPadding: const pw.EdgeInsets.all(8),
  cellStyle: const pw.TextStyle(fontSize: 11),
  columnWidths: const {0: pw.FlexColumnWidth(2), 1: pw.FlexColumnWidth(3)},
  cellAlignment: pw.Alignment.topLeft,
  border: pw.TableBorder.all(color: PdfColors.grey400, width: 0.5),
);

String _label(String key) {
  final value = key
      .replaceAll('_', ' ')
      .replaceAllMapped(
        RegExp(r'([a-z])([A-Z])'),
        (match) => '${match[1]} ${match[2]}',
      );
  return value.isEmpty
      ? 'Dato'
      : '${value[0].toUpperCase()}${value.substring(1)}';
}

String _value(dynamic value) {
  if (value is DateTime) return formatDateTime(value);
  if (value is bool) return value ? 'Sí' : 'No';
  if (value is Map) {
    return value.entries
        .map(
          (entry) => '${_label(entry.key.toString())}: ${_value(entry.value)}',
        )
        .join('; ');
  }
  if (value is Iterable) return value.map(_value).join(', ');
  return value.toString();
}

// Standard PDF fonts cover Spanish and Latin-1. Preserve that text and use a
// visible placeholder for unsupported characters instead of fetching fonts.
String _pdfText(String value) => String.fromCharCodes(
  value.runes.map((rune) {
    if (rune == 10 || rune == 13 || (rune >= 32 && rune <= 255)) return rune;
    return 63;
  }),
);

// Short blocks allow long observations to flow across pages in MultiPage.
List<pw.Widget> _paragraphs(String text) {
  final clean = _pdfText(text);
  final blocks = <pw.Widget>[];
  for (var offset = 0; offset < clean.length;) {
    var end = (offset + 500).clamp(0, clean.length);
    if (end < clean.length) {
      final space = clean.lastIndexOf(' ', end);
      if (space > offset) end = space + 1;
    }
    blocks.add(
      pw.Padding(
        padding: const pw.EdgeInsets.only(bottom: 6),
        child: pw.Text(
          clean.substring(offset, end),
          style: const pw.TextStyle(fontSize: 11),
        ),
      ),
    );
    offset = end;
  }
  return blocks;
}
