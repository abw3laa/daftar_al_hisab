import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../models/journal_entry.dart';
import '../models/payment.dart';
import '../models/payroll_period.dart';
import '../models/worker.dart';
import '../models/workshop.dart';

class BackupService {
  /// Reject incomplete, unrelated or newer backup formats before any writes.
  static void validateBackup(Map<String, dynamic> data) {
    final version = data['backup_version'];
    if (data['app'] != 'daftar_al_hisab' ||
        (version != null && (version is! int || version < 1 || version > 3))) {
      throw const FormatException('Invalid or unsupported Daftar Al-Hisab backup');
    }
    for (final key in ['workers', 'workshops', 'journal_entries', 'payments', 'payroll_periods']) {
      if (key == 'payroll_periods' && data[key] == null && version != 3) continue;
      final list = data[key];
      if (list is! List) throw FormatException('Missing backup table: $key');
      final ids = <String>{};
      for (final row in list) {
        if (row is! Map || row['id'] is! String ||
            (row['id'] as String).trim().isEmpty || !ids.add(row['id'] as String)) {
          throw FormatException('Invalid or duplicate record in $key');
        }
        if (key == 'payroll_periods' &&
            (row['year'] is! int || row['month'] is! int ||
             (row['month'] as int) < 1 || (row['month'] as int) > 12 ||
             !['open', 'closed'].contains(row['status']))) {
          throw const FormatException('Invalid payroll period');
        }
        for (final field in ['created_at', if (key == 'journal_entries' || key == 'payments') 'date']) {
          final value = row[field];
          if (value is! String || DateTime.tryParse(value) == null) {
            throw FormatException('Invalid $field in $key');
          }
        }
      }
    }
  }

  static Map<String, dynamic> buildBackupMap({
    required List<Worker> workers,
    required List<Workshop> workshops,
    required List<JournalEntry> journalEntries,
    required List<Payment> payments,
    List<PayrollPeriod> payrollPeriods = const [],
  }) {
    return {
      'app': 'daftar_al_hisab',
      'backup_version': 3,
      'exported_at': DateTime.now().toIso8601String(),
      'workers': workers.map((w) => w.toMap()).toList(),
      'workshops': workshops.map((w) => w.toMap()).toList(),
      'journal_entries': journalEntries.map((j) => j.toMap()).toList(),
      'payments': payments.map((p) => p.toMap()).toList(),
      'payroll_periods': payrollPeriods.map((p) => p.toMap()).toList(),
    };
  }

  /// Builds a JSON backup file containing every worker, workshop, journal
  /// entry, and payment, then opens the system share sheet so the user can
  /// save it to Drive/WhatsApp/local storage/etc.
  static Future<void> exportAndShare({
    required List<Worker> workers,
    required List<Workshop> workshops,
    required List<JournalEntry> journalEntries,
    required List<Payment> payments,
    List<PayrollPeriod> payrollPeriods = const [],
  }) async {
    final data = buildBackupMap(
      workers: workers,
      workshops: workshops,
      journalEntries: journalEntries,
      payments: payments,
      payrollPeriods: payrollPeriods,
    );

    final jsonString = const JsonEncoder.withIndent('  ').convert(data);
    final dir = await getTemporaryDirectory();
    final stamp = DateTime.now().toIso8601String().replaceAll(':', '-');
    final file = File('${dir.path}/daftar_al_hisab_backup_$stamp.json');
    await file.writeAsString(jsonString);

    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path)],
        text: 'نسخة احتياطية من بيانات دفتر الحساب',
      ),
    );
  }

  /// Lets the user pick a previously exported JSON backup file and returns
  /// the parsed contents, or null if they cancelled the picker.
  static Future<Map<String, dynamic>?> pickAndParseBackupFile() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['json'],
    );
    if (result == null || result.files.isEmpty) return null;

    final path = result.files.single.path;
    if (path == null) return null;

    final content = await File(path).readAsString();
    final json = jsonDecode(content) as Map<String, dynamic>;
    validateBackup(json);
    return json;
  }
}
