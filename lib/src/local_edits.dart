/// Texts in the ARB files of an app that the service never received.
///
/// A pull rewrites every ARB from the service. A key only the template holds
/// was already protected (`localOnlyKeys`); a text was not. A developer who
/// wrote the English of ten new keys into `app_en.arb`, imported the German
/// template and built the app before importing the English lost all ten: the
/// build's sync wrote the service's copy over them.
///
/// Two things tell such a text from one that is merely older than the
/// service's:
///
/// * what the last sync wrote is kept beside the app ([PulledState]), so a
///   value that differs from it was changed here since;
/// * with nothing on record (a fresh checkout), a translation is unsent when
///   the service holds no text of its own for it: nothing, or the source text.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;

/// One text a pull would overwrite and lose.
class LocalEdit {
  const LocalEdit({
    required this.file,
    required this.locale,
    required this.key,
    required this.local,
    required this.service,
    required this.sinceLastSync,
  });

  /// `app_en.arb`.
  final String file;
  final String locale;
  final String key;

  /// What the file holds, and what the service does (empty for nothing).
  final String local;
  final String service;

  /// The last sync is on record and the value changed after it. False when
  /// nothing is on record and the service has no text of its own for the key.
  final bool sinceLastSync;

  /// One line for the list a refused pull prints.
  String describe() {
    final String mine = _short(local);
    if (!sinceLastSync) {
      return '$key: "$mine" (the service has no translation yet)';
    }
    return service.isEmpty
        ? '$key: "$mine" (written here since the last sync)'
        : '$key: "$mine" (changed here since the last sync; the service '
            'has "${_short(service)}")';
  }

  static String _short(final String text) {
    final String line = text.replaceAll('\n', ' ');
    return line.length > 60 ? '${line.substring(0, 57)}…' : line;
  }
}

/// Whether this runs on a build agent (`CI` or `TF_BUILD` set): its checkout
/// is thrown away after the build, so nothing on it can be lost.
bool onBuildAgent([final Map<String, String>? environment]) {
  final Map<String, String> env = environment ?? Platform.environment;
  bool isSet(final String? v) =>
      v != null && v.isNotEmpty && v != '0' && v.toLowerCase() != 'false';
  return isSet(env['CI']) || isSet(env['TF_BUILD']);
}

/// A short stamp of a value, the same on every machine and Dart version.
String valueStamp(final String value) {
  int hash = 0x811c9dc5;
  for (final int byte in utf8.encode(value)) {
    hash ^= byte;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

/// The message texts of an ARB by key; empty when the file is missing or is
/// not an ARB.
Map<String, String> arbTexts(final File file) {
  if (!file.existsSync()) return const <String, String>{};
  final Object? decoded;
  try {
    decoded = jsonDecode(file.readAsStringSync());
  } on FormatException {
    return const <String, String>{};
  }
  if (decoded is! Map<String, dynamic>) return const <String, String>{};
  return <String, String>{
    for (final MapEntry<String, dynamic> e in decoded.entries)
      if (!e.key.startsWith('@') && e.value is String) e.key: e.value as String,
  };
}

/// What the last sync wrote into an ARB folder, as a stamp per text.
///
/// Kept in the app's `.dart_tool`, which no Flutter project commits: a fresh
/// checkout and a build agent have none, and say so by returning null.
class PulledState {
  PulledState._(this._files);

  /// File name to key to [valueStamp].
  final Map<String, Map<String, String>> _files;

  /// The stamp the last sync left for [key] of [file], or null when that
  /// sync did not write it.
  String? stamp(final String file, final String key) => _files[file]?[key];

  /// The app holding [arbDir]: the nearest folder upward with a
  /// `pubspec.yaml`. Null for a folder outside any Dart package.
  static Directory? _appRoot(final String arbDir) {
    Directory dir = Directory(path.normalize(path.absolute(arbDir)));
    while (true) {
      if (File(path.join(dir.path, 'pubspec.yaml')).existsSync()) return dir;
      final Directory parent = dir.parent;
      if (parent.path == dir.path) return null;
      dir = parent;
    }
  }

  static File? _store(final String arbDir) {
    final Directory? root = _appRoot(arbDir);
    return root == null
        ? null
        : File(path.join(
            root.path, '.dart_tool', 'flutterlocalisation', 'pulled.json'));
  }

  static String _slot(final File store, final String arbDir) => path
      .relative(path.absolute(arbDir), from: store.parent.parent.parent.path)
      .replaceAll(r'\', '/');

  static Map<String, dynamic> _readAll(final File store) {
    try {
      final Object? all = jsonDecode(store.readAsStringSync());
      if (all is Map<String, dynamic>) return all;
    } on Object {
      // Missing or unreadable: nothing is on record.
    }
    return <String, dynamic>{};
  }

  /// What is on record for [arbDir], or null when nothing is.
  static PulledState? read(final String arbDir) {
    final File? store = _store(arbDir);
    if (store == null) return null;
    final Object? slot = _readAll(store)[_slot(store, arbDir)];
    if (slot is! Map<String, dynamic>) return null;
    return PulledState._(<String, Map<String, String>>{
      for (final MapEntry<String, dynamic> file in slot.entries)
        if (file.value is Map<String, dynamic>)
          file.key: <String, String>{
            for (final MapEntry<String, dynamic> e
                in (file.value as Map<String, dynamic>).entries)
              e.key: '${e.value}',
          },
    });
  }

  /// Record the ARB files of [arbDir] as they are now: call it right after a
  /// sync wrote them. Does nothing outside a Dart package, and never fails a
  /// sync over a folder that cannot be written.
  static void record(final String arbDir) {
    final File? store = _store(arbDir);
    final Directory dir = Directory(arbDir);
    if (store == null || !dir.existsSync()) return;
    try {
      final Map<String, dynamic> all = _readAll(store);
      all[_slot(store, arbDir)] = <String, Map<String, String>>{
        for (final FileSystemEntity entity in dir.listSync())
          if (entity is File && entity.path.endsWith('.arb'))
            path.basename(entity.path): <String, String>{
              for (final MapEntry<String, String> e in arbTexts(entity).entries)
                e.key: valueStamp(e.value),
            },
      };
      store.parent.createSync(recursive: true);
      store.writeAsStringSync(jsonEncode(all));
    } on FileSystemException {
      // The next pull falls back to what the service holds.
    }
  }
}

/// The texts of the ARB files in [dir] that the service does not hold and a
/// pull would overwrite.
///
/// [files] names the ARB of each locale the pull writes, [service] is what
/// the service holds as the pull would write it (locale to key to text) and
/// [baseCode] its source language. Keys the service does not have at all are
/// left to `localOnlyKeys`.
List<LocalEdit> unsentEdits({
  required final String dir,
  required final Map<String, String> files,
  required final Map<String, Map<String, String>> service,
  required final String baseCode,
  final PulledState? state,
}) {
  final Map<String, String> serviceBase =
      service[baseCode] ?? const <String, String>{};
  final Map<String, String> localBase = files[baseCode] == null
      ? const <String, String>{}
      : arbTexts(File(path.join(dir, files[baseCode])));
  final List<LocalEdit> edits = <LocalEdit>[];
  for (final MapEntry<String, String> entry in files.entries) {
    final String locale = entry.key;
    final String file = entry.value;
    final Map<String, String> held =
        service[locale] ?? const <String, String>{};
    for (final MapEntry<String, String> text
        in arbTexts(File(path.join(dir, file))).entries) {
      final String key = text.key;
      final String local = text.value;
      final String? source = serviceBase[key];
      if (source == null) continue;
      final String theirs = held[key] ?? '';
      // A regional variant with no text of its own ships its language's: the
      // ARB repository writes the pt text into app_pt_BR.arb, and a later
      // `git pull` of that repository brings a newer one.
      final String? inherited =
          service[locale.split(RegExp('[-_]')).first]?[key];
      if (local == theirs || local == inherited) continue;
      final String? stamp = state?.stamp(file, key);
      if (stamp != null) {
        // Untouched since the last sync: the service's text is the newer one.
        if (stamp == valueStamp(local)) continue;
        edits.add(LocalEdit(
          file: file,
          locale: locale,
          key: key,
          local: local,
          service: theirs,
          sinceLastSync: true,
        ));
        continue;
      }
      if (locale == baseCode || local.trim().isEmpty) continue;
      final bool serviceHasNone = theirs.trim().isEmpty || theirs == source;
      if (serviceHasNone && local != source && local != localBase[key]) {
        edits.add(LocalEdit(
          file: file,
          locale: locale,
          key: key,
          local: local,
          service: theirs,
          sinceLastSync: false,
        ));
      }
    }
  }
  return edits;
}

/// The lines a refused or warned pull prints for [edits], file by file.
List<String> describeEdits(final List<LocalEdit> edits,
    {final int shown = 20}) {
  final Map<String, List<LocalEdit>> byFile = <String, List<LocalEdit>>{};
  for (final LocalEdit e in edits) {
    byFile.putIfAbsent(e.file, () => <LocalEdit>[]).add(e);
  }
  return <String>[
    for (final MapEntry<String, List<LocalEdit>> f
        in byFile.entries) ...<String>[
      '${f.key} has ${f.value.length} text(s) the service does not have:',
      for (final LocalEdit e in f.value.take(shown)) '  ${e.describe()}',
      if (f.value.length > shown) '  … and ${f.value.length - shown} more.',
    ],
  ];
}

/// The part of an ARB that holds [keys]: their texts, their `@key` entries
/// and `@@locale`. What an adoption imports, so nothing else is touched.
String arbSlice(final File file, final Iterable<String> keys) {
  final Map<String, dynamic> arb =
      jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  return jsonEncode(<String, dynamic>{
    if (arb['@@locale'] != null) '@@locale': arb['@@locale'],
    for (final String key in keys) ...<String, dynamic>{
      key: arb[key],
      if (arb['@$key'] != null) '@$key': arb['@$key'],
    },
  });
}
