import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../data/repositories/ganadero_repository.dart';
import '../common/bovisense_ui.dart';

/// Embedded in a saved predio's detail view. Saving that predio is independent
/// of Storage availability; a failed upload retains its bytes for retry.
class PredioPhotoPreview extends StatefulWidget {
  const PredioPhotoPreview({super.key, required this.predioId});
  final String predioId;
  @override
  State<PredioPhotoPreview> createState() => _PredioPhotoPreviewState();
}

class _PredioPhotoPreviewState extends State<PredioPhotoPreview> {
  late final Future<String?> _url;
  @override
  void initState() {
    super.initState();
    _url = context
        .read<GanaderoRepository>()
        .farmGet('/predios/${Uri.encodeComponent(widget.predioId)}/fotos')
        .then((value) {
          final photos = value['fotos'] as List;
          return photos.isEmpty ? null : photos.first['url'] as String?;
        })
        .catchError((Object _) => null);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<String?>(
    future: _url,
    builder: (_, snapshot) {
      if (snapshot.data == null) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Image.network(
            snapshot.data!,
            height: 130,
            width: double.infinity,
            fit: BoxFit.cover,
            semanticLabel: 'Fotografía del predio',
            errorBuilder: (_, error, trace) => const SizedBox.shrink(),
          ),
        ),
      );
    },
  );
}

class PredioPhotos extends StatefulWidget {
  const PredioPhotos({super.key, required this.predioId});

  final String predioId;

  @override
  State<PredioPhotos> createState() => _PredioPhotosState();
}

class _PredioPhotosState extends State<PredioPhotos> {
  static const _maxBytes = 5 * 1024 * 1024;
  final _picker = ImagePicker();
  List<({String id, String url})> _photos = [];
  Uint8List? _pending;
  String? _pendingMime;
  String? _error;
  bool _loading = true;
  bool _busy = false;
  int _epoch = 0;

  String get _path => '/predios/${Uri.encodeComponent(widget.predioId)}/fotos';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant PredioPhotos oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.predioId != widget.predioId) {
      _epoch++;
      _photos = [];
      _pending = null;
      _pendingMime = null;
      _busy = false;
      _load();
    }
  }

  bool _current(int epoch) => mounted && epoch == _epoch;

  String _message(Object error) => error is PlatformException
      ? 'No se pudo abrir la cámara o la galería. Revisa los permisos e inténtalo de nuevo.'
      : error.toString().replaceFirst('Exception: ', '');

  Future<void> _load() async {
    final epoch = _epoch;
    final repository = context.read<GanaderoRepository>();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final response = await repository.farmGet(_path);
      final raw = response['fotos'];
      if (raw is! List) {
        throw const FormatException('No se pudo leer la lista de fotos.');
      }
      final photos = raw.map((item) {
        if (item is! Map || item['id'] is! String || item['url'] is! String) {
          throw const FormatException('No se pudo leer una foto del predio.');
        }
        final url = item['url'] as String;
        final uri = Uri.tryParse(url);
        if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
          throw const FormatException('El enlace de una foto no es válido.');
        }
        return (id: item['id'] as String, url: url);
      }).toList();
      if (_current(epoch)) setState(() => _photos = photos);
    } catch (error) {
      if (_current(epoch)) setState(() => _error = _message(error));
    } finally {
      if (_current(epoch)) setState(() => _loading = false);
    }
  }

  Future<void> _pick(ImageSource source) async {
    if (_busy || _loading || _photos.length >= 3) return;
    final epoch = _epoch;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final selected = await _picker.pickImage(
        source: source,
        maxWidth: 1600,
        imageQuality: 85,
        requestFullMetadata: false,
      );
      if (selected == null || !_current(epoch)) return;
      if (await selected.length() > _maxBytes) {
        throw Exception('La foto supera 5 MB. Selecciona una más pequeña.');
      }
      final bytes = await selected.readAsBytes();
      if (bytes.isEmpty || bytes.length > _maxBytes) {
        throw Exception('Selecciona una foto de hasta 5 MB.');
      }
      final mime = _imageMime(bytes);
      if (mime == null) throw Exception('Selecciona una foto JPEG o PNG.');
      if (!_current(epoch)) return;
      setState(() {
        _pending = bytes;
        _pendingMime = mime;
      });
      await _upload(epoch);
    } catch (error) {
      if (_current(epoch)) setState(() => _error = _message(error));
    } finally {
      if (_current(epoch)) setState(() => _busy = false);
    }
  }

  static String? _imageMime(Uint8List bytes) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xff &&
        bytes[1] == 0xd8 &&
        bytes[2] == 0xff) {
      return 'image/jpeg';
    }
    const png = [137, 80, 78, 71, 13, 10, 26, 10];
    if (bytes.length >= png.length) {
      for (var i = 0; i < png.length; i++) {
        if (bytes[i] != png[i]) return null;
      }
      return 'image/png';
    }
    return null;
  }

  Future<void> _upload(int epoch) async {
    final bytes = _pending;
    final mime = _pendingMime;
    if (bytes == null || mime == null || !_current(epoch)) return;
    await context.read<GanaderoRepository>().uploadPredioPhoto(
      widget.predioId,
      bytes,
      mime,
    );
    if (!_current(epoch)) return;
    setState(() {
      _pending = null;
      _pendingMime = null;
    });
    await _load();
  }

  Future<void> _retry() async {
    if (_busy || _loading) return;
    if (_pending == null) return _load();
    final epoch = _epoch;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _upload(epoch);
    } catch (error) {
      if (_current(epoch)) setState(() => _error = _message(error));
    } finally {
      if (_current(epoch)) setState(() => _busy = false);
    }
  }

  Future<void> _delete(String id, int number) async {
    if (_busy || _loading) return;
    final epoch = _epoch;
    final repository = context.read<GanaderoRepository>();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('¿Eliminar foto $number?'),
        content: const Text('La foto se quitará de este predio.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Conservar'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Eliminar foto'),
          ),
        ],
      ),
    );
    if (confirmed != true || !_current(epoch) || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await repository.farmDelete('$_path/${Uri.encodeComponent(id)}');
      if (_current(epoch)) {
        setState(() => _photos.removeWhere((photo) => photo.id == id));
      }
    } catch (error) {
      if (_current(epoch)) setState(() => _error = _message(error));
    } finally {
      if (_current(epoch)) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final canAdd =
        !_loading &&
        !_busy &&
        _error == null &&
        _pending == null &&
        _photos.length < 3;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Fotos del predio', style: theme.textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(
          'Hasta 3 fotos privadas · JPEG o PNG · 5 MB por foto',
          style: theme.textTheme.bodyMedium,
        ),
        const SizedBox(height: 12),
        if (_loading || _busy) ...[
          Semantics(
            liveRegion: true,
            label: _loading ? 'Cargando fotos' : 'Procesando foto',
            child: const LinearProgressIndicator(),
          ),
          const SizedBox(height: 12),
        ],
        if (_error != null) ...[
          StatusBanner(
            title: 'No se pudo completar la acción',
            description: _error,
            tone: StatusBannerTone.error,
            action: TextButton.icon(
              onPressed: _busy || _loading ? null : _retry,
              icon: const Icon(Icons.refresh),
              label: Text(
                _pending == null ? 'Actualizar fotos' : 'Reintentar carga',
              ),
            ),
          ),
          const SizedBox(height: 12),
        ],
        if (!_loading && _photos.isEmpty && _error == null && _pending == null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              'Aún no hay fotos. Añade una vista del terreno o sus instalaciones.',
              style: theme.textTheme.bodyMedium,
            ),
          ),
        if (_photos.isNotEmpty)
          LayoutBuilder(
            builder: (context, constraints) {
              final columns = constraints.maxWidth >= 600
                  ? 3
                  : constraints.maxWidth >= 360
                  ? 2
                  : 1;
              final width =
                  (constraints.maxWidth - 12 * (columns - 1)) / columns;
              return Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  for (var i = 0; i < _photos.length; i++)
                    SizedBox(
                      width: width,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(12),
                            child: AspectRatio(
                              aspectRatio: 4 / 3,
                              child: Image.network(
                                _photos[i].url,
                                fit: BoxFit.cover,
                                semanticLabel: 'Foto ${i + 1} del predio',
                                loadingBuilder: (context, child, progress) =>
                                    progress == null
                                    ? child
                                    : const Center(
                                        child: CircularProgressIndicator(),
                                      ),
                                errorBuilder: (context, error, stack) =>
                                    ColoredBox(
                                      color: AppColors.surfaceAlt,
                                      child: Center(
                                        child: TextButton.icon(
                                          onPressed: _loading || _busy
                                              ? null
                                              : _load,
                                          icon: const Icon(Icons.refresh),
                                          label: const Text('Recargar foto'),
                                        ),
                                      ),
                                    ),
                              ),
                            ),
                          ),
                          TextButton.icon(
                            onPressed: _busy || _loading
                                ? null
                                : () => _delete(_photos[i].id, i + 1),
                            icon: const Icon(Icons.delete_outline),
                            label: Text('Eliminar foto ${i + 1}'),
                            style: TextButton.styleFrom(
                              minimumSize: const Size(48, 48),
                              foregroundColor: AppColors.danger,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              );
            },
          ),
        if (_pending != null) ...[
          const SizedBox(height: 12),
          Text(
            'Foto pendiente de subir. Tu selección se conserva mientras permanezcas aquí.',
            style: theme.textTheme.bodyMedium,
          ),
          TextButton(
            onPressed: _busy || _loading
                ? null
                : () => setState(() {
                    _pending = null;
                    _pendingMime = null;
                    _error = null;
                  }),
            child: const Text('Descartar selección'),
          ),
        ],
        const SizedBox(height: 12),
        if (_photos.length >= 3)
          Text(
            'Límite de 3 fotos alcanzado. Elimina una para añadir otra.',
            style: theme.textTheme.bodyMedium,
          )
        else
          Wrap(
            spacing: 12,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: canAdd ? () => _pick(ImageSource.gallery) : null,
                icon: const Icon(Icons.photo_library_outlined),
                label: const Text('Elegir foto'),
              ),
              OutlinedButton.icon(
                onPressed: canAdd ? () => _pick(ImageSource.camera) : null,
                icon: const Icon(Icons.camera_alt_outlined),
                label: const Text('Tomar foto'),
              ),
            ],
          ),
      ],
    );
  }
}
