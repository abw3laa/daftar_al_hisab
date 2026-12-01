import 'package:flutter_test/flutter_test.dart';
import 'package:daftar_al_hisab/services/backup_service.dart';

Map<String, dynamic> emptyBackup() => {
  'app': 'daftar_al_hisab',
  'backup_version': 3,
  'workers': [],
  'workshops': [],
  'journal_entries': [],
  'payments': [],
  'payroll_periods': [],
};

void main() {
  test('valid empty backup is accepted', () {
    expect(() => BackupService.validateBackup(emptyBackup()), returnsNormally);
  });
  test('incomplete backup is rejected', () {
    final backup = emptyBackup()..remove('payments');
    expect(() => BackupService.validateBackup(backup), throwsFormatException);
  });
  test('foreign or newer backup is rejected', () {
    expect(() => BackupService.validateBackup(emptyBackup()..['app'] = 'other'), throwsFormatException);
    expect(() => BackupService.validateBackup(emptyBackup()..['backup_version'] = 4), throwsFormatException);
  });
  test('duplicate record IDs are rejected', () {
    final record = {'id': 'w1', 'created_at': '2026-01-01'};
    final backup = emptyBackup()..['workers'] = [record, record];
    expect(() => BackupService.validateBackup(backup), throwsFormatException);
  });
  test('legacy backup without periods is accepted', () {
    final backup = emptyBackup();
    backup['backup_version'] = 2;
    backup.remove('payroll_periods');
    expect(() => BackupService.validateBackup(backup), returnsNormally);
  });
  test('invalid date is rejected', () {
    final backup = emptyBackup()..['payments'] = [
      {'id': 'p1', 'date': 'invalid', 'created_at': '2026-01-01'}
    ];
    expect(() => BackupService.validateBackup(backup), throwsFormatException);
  });
}
