import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import 'package:sqflite/sqflite.dart';

import '../db/database_helper.dart';
import '../l10n/app_localizations.dart';
import '../models/journal_entry.dart';
import '../models/payment.dart';
import '../models/payroll_period.dart';
import '../models/worker.dart';
import '../models/workshop.dart';
import '../services/backup_service.dart';
import '../services/cloud_backup_service.dart';
import '../services/notification_service.dart';

const _uuid = Uuid();

enum UsageMode { contractor, worker }

class AppData extends ChangeNotifier {
  final DatabaseHelper _dbHelper = DatabaseHelper.instance;

  List<Worker> workers = [];
  List<Workshop> workshops = [];
  List<JournalEntry> journalEntries = [];
  List<Payment> payments = [];
  List<PayrollPeriod> payrollPeriods = [];

  String currencySymbol = 'ل.ت';
  bool darkMode = false;
  bool dailyReminder = true;
  int reminderHour = 20;
  int reminderMinute = 0;
  AppLanguage language = AppLanguage.ar;
  UsageMode usageMode = UsageMode.contractor;
  String? myWorkerId;
  bool isLoading = true;

  bool autoCloudBackup = false;
  String? cloudAccountEmail;
  DateTime? lastCloudBackupAt;
  bool cloudBackupInProgress = false;
  Timer? _autoBackupDebounce;

  /// Convenience translation helper: `data.t('save')`.
  String t(String key) => AppLocalizations.t(key, language);

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    currencySymbol = prefs.getString('currency_symbol') ?? 'ل.ت';
    darkMode = prefs.getBool('dark_mode') ?? false;
    dailyReminder = prefs.getBool('daily_reminder') ?? true;
    reminderHour = prefs.getInt('reminder_hour') ?? 20;
    reminderMinute = prefs.getInt('reminder_minute') ?? 0;
    language = AppLanguageX.fromCode(prefs.getString('language') ?? 'ar');
    usageMode = (prefs.getString('usage_mode') ?? 'contractor') == 'worker'
        ? UsageMode.worker
        : UsageMode.contractor;
    myWorkerId = prefs.getString('my_worker_id');
    autoCloudBackup = prefs.getBool('auto_cloud_backup') ?? false;
    final lastBackupIso = prefs.getString('last_cloud_backup_at');
    lastCloudBackupAt =
        lastBackupIso == null ? null : DateTime.tryParse(lastBackupIso);
    await reloadAll();

    if (dailyReminder) {
      try {
        await NotificationService.instance.scheduleDailyReminder(
          hour: reminderHour,
          minute: reminderMinute,
          language: language,
        );
      } catch (e) {
        debugPrint('Reminder initialization failed: $e');
      }
    }

    // Silently restore a previous Google session (no UI) so cloud backup
    // status is accurate without the user having to sign in again.
    final account = await CloudBackupService.signInSilently();
    cloudAccountEmail = account?.email;
    notifyListeners();
  }

  Future<void> reloadAll() async {
    final db = await _dbHelper.database;
    await db.transaction((txn) async {
      final newWorkshops = (await txn.query('workshops', orderBy: 'created_at DESC')).map(Workshop.fromMap).toList();
      final newWorkers = (await txn.query('workers', orderBy: 'created_at DESC')).map(Worker.fromMap).toList();
      final newEntries = (await txn.query('journal_entries', orderBy: 'date DESC')).map(JournalEntry.fromMap).toList();
      final newPayments = (await txn.query('payments', orderBy: 'date DESC')).map(Payment.fromMap).toList();
      final newPeriods = (await txn.query('payroll_periods', orderBy: 'year DESC, month DESC')).map(PayrollPeriod.fromMap).toList();
      await _rebuildLedger(txn, newEntries, newPayments);
      workshops = newWorkshops;
      workers = newWorkers;
      journalEntries = newEntries;
      payments = newPayments;
      payrollPeriods = newPeriods;
    });
    isLoading = false;
    notifyListeners();
  }

  // ---------------- Payroll periods ----------------

  PayrollPeriod? payrollPeriodFor(DateTime date) {
    for (final p in payrollPeriods) {
      if (p.year == date.year && p.month == date.month) return p;
    }
    return null;
  }

  Future<PayrollPeriod> ensurePayrollPeriod(int year, int month) async {
    final existing = payrollPeriods.where((p) => p.year == year && p.month == month).firstOrNull;
    if (existing != null) return existing;
    final period = PayrollPeriod(id: _uuid.v4(), year: year, month: month);
    final db = await _dbHelper.database;
    await db.insert('payroll_periods', period.toMap());
    payrollPeriods.insert(0, period);
    notifyListeners();
    return period;
  }

  Future<void> closePayrollPeriod(PayrollPeriod period, {String notes = ''}) async {
    final db = await _dbHelper.database;
    period.status = 'closed';
    period.notes = notes;
    period.closedAt = DateTime.now();
    await db.update('payroll_periods', period.toMap(), where: 'id = ?', whereArgs: [period.id]);
    notifyListeners();
    _scheduleAutoBackup();
  }

  Future<void> reopenPayrollPeriod(PayrollPeriod period) async {
    final db = await _dbHelper.database;
    period.status = 'open';
    period.closedAt = null;
    await db.update('payroll_periods', period.toMap(), where: 'id = ?', whereArgs: [period.id]);
    notifyListeners();
    _scheduleAutoBackup();
  }

  // ---------------- Cloud backup (Google Drive) ----------------

  bool get isCloudSignedIn => cloudAccountEmail != null;

  Future<bool> signInToCloud() async {
    final account = await CloudBackupService.signIn();
    cloudAccountEmail = account?.email;
    notifyListeners();
    return account != null;
  }

  Future<void> signOutFromCloud() async {
    _autoBackupDebounce?.cancel();
    await CloudBackupService.signOut();
    cloudAccountEmail = null;
    notifyListeners();
  }

  Future<void> setAutoCloudBackup(bool value) async {
    autoCloudBackup = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('auto_cloud_backup', value);
    notifyListeners();
    if (value && isCloudSignedIn) {
      await backupNowToCloud();
    }
  }

  /// Uploads the current data to Google Drive right now (used by the manual
  /// "Backup now" button, and internally after every data change when auto
  /// backup is enabled).
  Future<bool> backupNowToCloud() async {
    if (!isCloudSignedIn || cloudBackupInProgress || isLoading) return false;
    cloudBackupInProgress = true;
    notifyListeners();
    try {
      final map = BackupService.buildBackupMap(
        workers: workers,
        workshops: workshops,
        journalEntries: journalEntries,
        payments: payments,
        payrollPeriods: payrollPeriods,
      );
      await CloudBackupService.uploadBackup(map);
      lastCloudBackupAt = DateTime.now();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          'last_cloud_backup_at', lastCloudBackupAt!.toIso8601String());
      return true;
    } catch (_) {
      return false;
    } finally {
      cloudBackupInProgress = false;
      notifyListeners();
    }
  }

  /// Downloads and applies the backup stored in the signed-in account's
  /// Google Drive, replacing all local data. Returns false if the account
  /// has no backup yet.
  Future<bool> restoreFromCloud() async {
    if (!isCloudSignedIn) return false;
    final json = await CloudBackupService.downloadBackup();
    if (json == null) return false;
    await importBackup(json);
    return true;
  }

  /// Schedules a debounced upload a few seconds after the most recent data
  /// change, so rapid successive edits don't each trigger a separate
  /// network upload.
  void _scheduleAutoBackup() {
    if (!autoCloudBackup || !isCloudSignedIn) return;
    _autoBackupDebounce?.cancel();
    _autoBackupDebounce = Timer(const Duration(seconds: 6), () {
      if (cloudBackupInProgress || isLoading) {
        _scheduleAutoBackup();
      } else {
        unawaited(backupNowToCloud());
      }
    });
  }

  @override
  void dispose() {
    _autoBackupDebounce?.cancel();
    super.dispose();
  }

  // ---------------- Settings ----------------

  Future<void> setCurrencySymbol(String symbol) async {
    currencySymbol = symbol;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('currency_symbol', symbol);
    notifyListeners();
  }

  Future<void> setDarkMode(bool value) async {
    darkMode = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('dark_mode', value);
    notifyListeners();
  }

  Future<void> setLanguage(AppLanguage value) async {
    language = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('language', value.code);
    notifyListeners();
    if (dailyReminder) {
      await NotificationService.instance.scheduleDailyReminder(
        hour: reminderHour,
        minute: reminderMinute,
        language: language,
      );
    }
  }

  Future<void> setUsageMode(UsageMode value) async {
    usageMode = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('usage_mode', value.name);
    notifyListeners();
  }

  Future<void> setMyWorkerId(String? id) async {
    myWorkerId = id;
    final prefs = await SharedPreferences.getInstance();
    if (id == null) {
      await prefs.remove('my_worker_id');
    } else {
      await prefs.setString('my_worker_id', id);
    }
    notifyListeners();
  }

  Future<void> setDailyReminder(bool value) async {
    dailyReminder = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('daily_reminder', value);
    notifyListeners();
    if (value) {
      final granted = await NotificationService.instance.requestPermission();
      if (granted) {
        await NotificationService.instance.scheduleDailyReminder(
          hour: reminderHour,
          minute: reminderMinute,
          language: language,
        );
      }
    } else {
      await NotificationService.instance.cancelDailyReminder();
    }
  }

  Future<void> setReminderTime(int hour, int minute) async {
    reminderHour = hour;
    reminderMinute = minute;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('reminder_hour', hour);
    await prefs.setInt('reminder_minute', minute);
    notifyListeners();
    if (dailyReminder) {
      await NotificationService.instance.scheduleDailyReminder(
        hour: hour,
        minute: minute,
        language: language,
      );
    }
  }

  // ---------------- Workshops ----------------

  Workshop? workshopById(String id) {
    try {
      return workshops.firstWhere((w) => w.id == id);
    } catch (_) {
      return null;
    }
  }

  /// Finds a workshop by (case-insensitive) name, or creates a new one.
  Future<Workshop> findOrCreateWorkshopByName(String name,
      {String location = ''}) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw ArgumentError('Workshop name is required');
    final existing = workshops.firstWhere(
      (w) => w.name.trim().toLowerCase() == trimmed.toLowerCase(),
      orElse: () => Workshop(id: '', name: ''),
    );
    if (existing.id.isNotEmpty) return existing;

    final workshop = Workshop(id: _uuid.v4(), name: trimmed, location: location);
    final db = await _dbHelper.database;
    await db.insert('workshops', workshop.toMap());
    workshops.insert(0, workshop);
    notifyListeners();
    _scheduleAutoBackup();
    return workshop;
  }

  Future<void> addWorkshop(Workshop workshop) async {
    final db = await _dbHelper.database;
    await db.insert('workshops', workshop.toMap());
    workshops.insert(0, workshop);
    notifyListeners();
    _scheduleAutoBackup();
  }

  Future<void> updateWorkshop(Workshop workshop) async {
    final db = await _dbHelper.database;
    await db.update('workshops', workshop.toMap(),
        where: 'id = ?', whereArgs: [workshop.id]);
    final idx = workshops.indexWhere((w) => w.id == workshop.id);
    if (idx != -1) workshops[idx] = workshop;
    notifyListeners();
    _scheduleAutoBackup();
  }

  Future<void> deleteWorkshop(String id) async {
    final db = await _dbHelper.database;
    for (final entry in entriesForWorkshop(id)) {
      _ensurePeriodOpen(entry.date);
    }
    await db.transaction((txn) async {
      await txn.delete('account_transactions',
          where: 'reference_type = ? AND reference_id IN (SELECT id FROM journal_entries WHERE workshop_id = ?)',
          whereArgs: ['journal', id]);
      await txn.delete('workshops', where: 'id = ?', whereArgs: [id]);
    });
    workshops.removeWhere((w) => w.id == id);
    journalEntries.removeWhere((j) => j.workshopId == id);
    for (final worker in workers) {
      if (worker.defaultWorkshopId == id) worker.defaultWorkshopId = null;
    }
    notifyListeners();
    _scheduleAutoBackup();
  }

  List<JournalEntry> entriesForWorkshop(String workshopId) =>
      journalEntries.where((j) => j.workshopId == workshopId).toList();

  int totalWorkDaysForWorkshop(String workshopId) =>
      entriesForWorkshop(workshopId).length;

  double totalCostForWorkshop(String workshopId) => entriesForWorkshop(workshopId)
      .fold(0.0, (sum, j) => sum + j.calculatedWage);

  DateTime? lastActivityForWorkshop(String workshopId) {
    final entries = entriesForWorkshop(workshopId);
    if (entries.isEmpty) return null;
    return entries
        .map((e) => e.createdAt)
        .reduce((a, b) => a.isAfter(b) ? a : b);
  }

  // ---------------- Workers ----------------

  Worker? workerById(String id) {
    try {
      return workers.firstWhere((w) => w.id == id);
    } catch (_) {
      return null;
    }
  }

  Future<void> addWorker(Worker worker) async {
    final db = await _dbHelper.database;
    await db.insert('workers', worker.toMap());
    workers.insert(0, worker);
    notifyListeners();
    _scheduleAutoBackup();
  }

  Future<void> updateWorker(Worker worker) async {
    final db = await _dbHelper.database;
    await db.update('workers', worker.toMap(),
        where: 'id = ?', whereArgs: [worker.id]);
    final idx = workers.indexWhere((w) => w.id == worker.id);
    if (idx != -1) workers[idx] = worker;
    notifyListeners();
    _scheduleAutoBackup();
  }

  Future<void> deleteWorker(String id) async {
    final db = await _dbHelper.database;
    for (final entry in entriesForWorker(id)) {
      _ensurePeriodOpen(entry.date);
    }
    for (final payment in paymentsForWorker(id)) {
      _ensurePeriodOpen(payment.date);
    }
    await db.delete('workers', where: 'id = ?', whereArgs: [id]);
    if (myWorkerId == id) await setMyWorkerId(null);
    workers.removeWhere((w) => w.id == id);
    journalEntries.removeWhere((j) => j.workerId == id);
    payments.removeWhere((p) => p.workerId == id);
    notifyListeners();
    _scheduleAutoBackup();
  }

  /// Finds a worker by (case-insensitive) name, or creates a new one.
  Future<Worker> findOrCreateWorkerByName(String name,
      {String profession = ''}) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw ArgumentError('Worker name is required');
    final existing = workers.firstWhere(
      (w) => w.name.trim().toLowerCase() == trimmed.toLowerCase(),
      orElse: () => Worker(id: '', name: ''),
    );
    if (existing.id.isNotEmpty) return existing;

    final worker = Worker(id: _uuid.v4(), name: trimmed, profession: profession);
    final db = await _dbHelper.database;
    await db.insert('workers', worker.toMap());
    workers.insert(0, worker);
    notifyListeners();
    _scheduleAutoBackup();
    return worker;
  }

  List<JournalEntry> entriesForWorker(String workerId) =>
      journalEntries.where((j) => j.workerId == workerId).toList()
        ..sort((a, b) => b.date.compareTo(a.date));

  List<Payment> paymentsForWorker(String workerId) =>
      payments.where((p) => p.workerId == workerId).toList()
        ..sort((a, b) => b.date.compareTo(a.date));

  double totalJournalForWorker(String workerId) =>
      entriesForWorker(workerId).fold(0.0, (sum, j) => sum + j.calculatedWage);

  double totalPaymentsForWorker(String workerId) =>
      paymentsForWorker(workerId).fold(0.0, (sum, p) => sum + p.amount);

  /// Balance owed to worker = total wages earned - total paid out.
  double balanceForWorker(String workerId) =>
      totalJournalForWorker(workerId) - totalPaymentsForWorker(workerId);

  /// Combined, date-sorted transaction feed for a worker (journal + payments).
  List<WorkerTransaction> transactionsForWorker(String workerId) {
    final list = <WorkerTransaction>[];
    for (final j in entriesForWorker(workerId)) {
      final base = language == AppLanguage.ar
          ? 'يومية عمل'
          : language == AppLanguage.tr
              ? 'Çalışma günü'
              : 'Work day';
      list.add(WorkerTransaction(
        date: j.date,
        isCredit: true,
        amount: j.calculatedWage,
        title: '$base${j.notes.isNotEmpty ? ' - ${j.notes}' : ''}',
        subtitle: workshopById(j.workshopId)?.name ?? '',
        journalEntry: j,
      ));
    }
    for (final p in paymentsForWorker(workerId)) {
      list.add(WorkerTransaction(
        date: p.date,
        isCredit: false,
        amount: p.amount,
        title: p.type.labelFor(language),
        subtitle: p.notes,
        payment: p,
      ));
    }
    list.sort((a, b) => b.date.compareTo(a.date));
    return list;
  }

  // ---------------- Journal Entries ----------------

  List<JournalEntry> entriesForDate(DateTime date) => journalEntries
      .where((j) =>
          j.date.year == date.year &&
          j.date.month == date.month &&
          j.date.day == date.day)
      .toList();

  Future<JournalEntry> addJournalEntry({
    required String workerName,
    required String workshopName,
    required double wage,
    double workFraction = 1.0,
    double overtimeHours = 0.0,
    double overtimeRate = 0.0,
    double deduction = 0.0,
    String notes = '',
    DateTime? date,
    bool present = true,
  }) async {
    final entryDate = date ?? DateTime.now();
    _ensurePeriodOpen(entryDate);
    _validateJournalAmounts(wage, workFraction, overtimeHours, overtimeRate, deduction);
    final worker = await findOrCreateWorkerByName(workerName);
    final workshop = await findOrCreateWorkshopByName(workshopName);

    final entry = JournalEntry(
      id: _uuid.v4(),
      workerId: worker.id,
      workshopId: workshop.id,
      date: entryDate,
      wage: wage,
      workFraction: workFraction,
      overtimeHours: overtimeHours,
      overtimeRate: overtimeRate,
      deduction: deduction,
      notes: notes,
      present: present,
    );

    final db = await _dbHelper.database;
    await db.transaction((txn) async {
      await txn.insert('journal_entries', entry.toMap());
      await _upsertJournalLedger(txn, entry);
    });
    journalEntries.insert(0, entry);
    notifyListeners();
    _scheduleAutoBackup();
    return entry;
  }

  /// Saves an entire batch atomically using selected IDs, not ambiguous names.
  Future<void> addJournalBatch(List<JournalEntry> entries) async {
    if (entries.isEmpty) return;
    for (final entry in entries) {
      _ensurePeriodOpen(entry.date);
      _validateJournalAmounts(entry.wage, entry.workFraction, entry.overtimeHours,
          entry.overtimeRate, entry.deduction);
    }
    final db = await _dbHelper.database;
    await db.transaction((txn) async {
      for (final entry in entries) {
        await txn.insert('journal_entries', entry.toMap());
        await _upsertJournalLedger(txn, entry);
      }
    });
    journalEntries.insertAll(0, entries);
    notifyListeners();
    _scheduleAutoBackup();
  }

  /// Throws when a journal/payment belongs to a closed payroll period.
  /// The check is synchronous because payrollPeriods is already kept in memory.
  void _ensurePeriodOpen(DateTime date) {
    final period = payrollPeriodFor(date);
    if (period?.isClosed ?? false) {
      throw StateError('لا يمكن تعديل حركة ضمن فترة محاسبية مغلقة: ${period!.label}');
    }
  }

  static void _validateJournalAmounts(double wage, double fraction,
      double hours, double rate, double deduction) {
    if ([wage, fraction, hours, rate, deduction].any((v) => !v.isFinite || v < 0) ||
        fraction > 1 || !(wage * fraction + hours * rate - deduction).isFinite) {
      throw ArgumentError('Invalid work entry amounts');
    }
  }

  Future<void> _checkStoredDate(DatabaseExecutor db, String table, String id) async {
    final rows = await db.query(table, columns: ['date'], where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) throw StateError('Record not found');
    _ensurePeriodOpen(DateTime.parse(rows.single['date'] as String));
  }

  Future<void> updateJournalEntry(JournalEntry entry) async {
    _ensurePeriodOpen(entry.date);
    _validateJournalAmounts(entry.wage, entry.workFraction, entry.overtimeHours,
        entry.overtimeRate, entry.deduction);
    final db = await _dbHelper.database;
    await db.transaction((txn) async {
      await _checkStoredDate(txn, 'journal_entries', entry.id);
      await txn.update('journal_entries', entry.toMap(),
          where: 'id = ?', whereArgs: [entry.id]);
      await _upsertJournalLedger(txn, entry);
    });
    final index = journalEntries.indexWhere((j) => j.id == entry.id);
    if (index != -1) journalEntries[index] = entry;
    notifyListeners();
    _scheduleAutoBackup();
  }

  Future<void> deleteJournalEntry(String id) async {
    final entry = journalEntries.firstWhere((j) => j.id == id);
    _ensurePeriodOpen(entry.date);
    final db = await _dbHelper.database;
    await db.transaction((txn) async {
      await _checkStoredDate(txn, 'journal_entries', id);
      await txn.delete('journal_entries', where: 'id = ?', whereArgs: [id]);
      await _deleteLedgerReference(txn, 'journal', id);
    });
    journalEntries.removeWhere((j) => j.id == id);
    notifyListeners();
    _scheduleAutoBackup();
  }

  // ---------------- Accounting ledger ----------------

  Future<void> _upsertJournalLedger(DatabaseExecutor db, JournalEntry entry) async {
    final amount = entry.calculatedWage;
    final existing = await db.query('account_transactions', where: 'reference_type = ? AND reference_id = ?', whereArgs: ['journal', entry.id], limit: 1);
    final map = {
      'id': existing.isEmpty ? 'ledger-j-${entry.id}' : existing.first['id'],
      'worker_id': entry.workerId, 'workshop_id': entry.workshopId, 'date': entry.date.toIso8601String(),
      'type': 'wage', 'description': entry.present ? 'أجر يومية' : 'غياب', 'debit': 0.0, 'credit': amount,
      'reference_type': 'journal', 'reference_id': entry.id, 'created_at': entry.createdAt.toIso8601String(),
    };
    if (existing.isEmpty) {
      await db.insert('account_transactions', map);
    } else {
      await db.update('account_transactions', map, where: 'id = ?', whereArgs: [existing.first['id']]);
    }
  }

  Future<void> _upsertPaymentLedger(DatabaseExecutor db, Payment payment) async {
    final existing = await db.query('account_transactions', where: 'reference_type = ? AND reference_id = ?', whereArgs: ['payment', payment.id], limit: 1);
    final map = {
      'id': existing.isEmpty ? 'ledger-p-${payment.id}' : existing.first['id'], 'worker_id': payment.workerId,
      'date': payment.date.toIso8601String(), 'type': 'payment', 'description': payment.type.labelFor(language),
      'debit': payment.amount, 'credit': 0.0, 'reference_type': 'payment', 'reference_id': payment.id,
      'created_at': payment.createdAt.toIso8601String(),
    };
    if (existing.isEmpty) {
      await db.insert('account_transactions', map);
    } else {
      await db.update('account_transactions', map, where: 'id = ?', whereArgs: [existing.first['id']]);
    }
  }

  Future<void> _deleteLedgerReference(DatabaseExecutor db, String type, String id) async {
    await db.delete('account_transactions', where: 'reference_type = ? AND reference_id = ?', whereArgs: [type, id]);
  }

  Future<void> rebuildAccountingLedger() async {
    final db = await _dbHelper.database;
    await db.transaction((txn) async {
      await _rebuildLedger(txn, journalEntries, payments);
    });
  }

  Future<void> _rebuildLedger(DatabaseExecutor db, List<JournalEntry> entries,
      List<Payment> allPayments) async {
    await db.delete('account_transactions');
    for (final j in entries) {
      await _upsertJournalLedger(db, j);
    }
    for (final p in allPayments) {
      await _upsertPaymentLedger(db, p);
    }
  }

  Future<List<Map<String, dynamic>>> ledgerForWorker(String workerId, {DateTime? from, DateTime? to}) async {
    final db = await _dbHelper.database;
    final clauses = <String>['worker_id = ?']; final args = <dynamic>[workerId];
    if (from != null) { clauses.add('date >= ?'); args.add(from.toIso8601String()); }
    if (to != null) { clauses.add('date < ?'); args.add(to.toIso8601String()); }
    return db.query('account_transactions', where: clauses.join(' AND '), whereArgs: args, orderBy: 'date ASC, created_at ASC');
  }

  Future<WorkerAccounting> accountingForWorker(String workerId, {DateTime? from, DateTime? to}) async {
    final rows = await ledgerForWorker(workerId, from: from, to: to); var credits = 0.0; var debits = 0.0;
    for (final row in rows) { credits += (row['credit'] as num? ?? 0).toDouble(); debits += (row['debit'] as num? ?? 0).toDouble(); }
    return WorkerAccounting(earned: credits, paid: debits, balance: credits - debits, transactions: rows);
  }

  Future<CompanyAccounting> companyAccounting({DateTime? from, DateTime? to}) async {
    final db = await _dbHelper.database; final clauses = <String>[]; final args = <dynamic>[];
    if (from != null) { clauses.add('date >= ?'); args.add(from.toIso8601String()); }
    if (to != null) { clauses.add('date < ?'); args.add(to.toIso8601String()); }
    final rows = await db.query('account_transactions', where: clauses.isEmpty ? null : clauses.join(' AND '), whereArgs: clauses.isEmpty ? null : args);
    var earned = 0.0; var paid = 0.0;
    for (final row in rows) { earned += (row['credit'] as num? ?? 0).toDouble(); paid += (row['debit'] as num? ?? 0).toDouble(); }
    return CompanyAccounting(totalWages: earned, totalPayments: paid, outstanding: earned - paid);
  }
  // ---------------- Payments ----------------

  Future<Payment> addPayment({
    required String workerId,
    required double amount,
    PaymentType type = PaymentType.advance,
    String notes = '',
    DateTime? date,
  }) async {
    final paymentDate = date ?? DateTime.now();
    _ensurePeriodOpen(paymentDate);
    if (!amount.isFinite || amount <= 0) throw ArgumentError('Invalid payment amount');
    final payment = Payment(
      id: _uuid.v4(),
      workerId: workerId,
      date: paymentDate,
      amount: amount,
      type: type,
      notes: notes,
    );
    final db = await _dbHelper.database;
    await db.transaction((txn) async {
      await txn.insert('payments', payment.toMap());
      await _upsertPaymentLedger(txn, payment);
    });
    payments.insert(0, payment);
    notifyListeners();
    _scheduleAutoBackup();
    return payment;
  }

  Future<void> updatePayment(Payment payment) async {
    _ensurePeriodOpen(payment.date);
    if (!payment.amount.isFinite || payment.amount <= 0) throw ArgumentError('Invalid payment amount');
    final db = await _dbHelper.database;
    await db.transaction((txn) async {
      await _checkStoredDate(txn, 'payments', payment.id);
      await txn.update('payments', payment.toMap(),
          where: 'id = ?', whereArgs: [payment.id]);
      await _upsertPaymentLedger(txn, payment);
    });
    final index = payments.indexWhere((p) => p.id == payment.id);
    if (index != -1) payments[index] = payment;
    notifyListeners();
    _scheduleAutoBackup();
  }

  Future<void> deletePayment(String id) async {
    final payment = payments.firstWhere((p) => p.id == id);
    _ensurePeriodOpen(payment.date);
    final db = await _dbHelper.database;
    await db.transaction((txn) async {
      await _checkStoredDate(txn, 'payments', id);
      await txn.delete('payments', where: 'id = ?', whereArgs: [id]);
      await _deleteLedgerReference(txn, 'payment', id);
    });
    payments.removeWhere((p) => p.id == id);
    notifyListeners();
    _scheduleAutoBackup();
  }

  // ---------------- Global stats ----------------

  double get totalOwedToAllWorkers => workers.fold(
      0.0,
      (sum, w) => sum +
          (balanceForWorker(w.id) > 0 ? balanceForWorker(w.id) : 0.0));

  double get totalWagesThisMonth {
    final now = DateTime.now();
    return journalEntries
        .where((j) => j.date.year == now.year && j.date.month == now.month)
        .fold(0.0, (sum, j) => sum + j.calculatedWage);
  }

  Future<void> wipeAllData() async {
    _autoBackupDebounce?.cancel();
    await _dbHelper.wipeAllData();
    await setMyWorkerId(null);
    await reloadAll();
  }

  /// Replaces all local data with the contents of a previously exported
  /// backup (see BackupService.exportAndShare for the JSON shape).
  Future<void> importBackup(Map<String, dynamic> json) async {
    BackupService.validateBackup(json);
    List<Map<String, dynamic>> rows(String key) =>
        ((json[key] as List?) ?? const []).map((row) => Map<String, dynamic>.from(row as Map)).toList();
    final entries = rows('journal_entries').map(JournalEntry.fromMap).toList();
    final allPayments = rows('payments').map(Payment.fromMap).toList();
    for (final entry in entries) {
      _validateJournalAmounts(entry.wage, entry.workFraction, entry.overtimeHours,
          entry.overtimeRate, entry.deduction);
    }
    for (final payment in allPayments) {
      if (!payment.amount.isFinite || payment.amount <= 0) {
        throw const FormatException('Invalid payment amount');
      }
    }
    // Validate model fields before opening the transaction.
    final importedWorkers = rows('workers').map(Worker.fromMap).toList();
    final importedWorkshops = rows('workshops').map(Workshop.fromMap).toList();
    final importedPeriods = rows('payroll_periods').map(PayrollPeriod.fromMap).toList();
    _autoBackupDebounce?.cancel();
    final db = await _dbHelper.database;
    await db.transaction((txn) async {
      await _dbHelper.clearTables(txn);
      final batch = txn.batch();
      for (final w in importedWorkshops) { batch.insert('workshops', w.toMap()); }
      for (final w in importedWorkers) { batch.insert('workers', w.toMap()); }
      for (final j in entries) { batch.insert('journal_entries', j.toMap()); }
      for (final p in allPayments) { batch.insert('payments', p.toMap()); }
      for (final p in importedPeriods) { batch.insert('payroll_periods', p.toMap()); }
      await batch.commit(noResult: true);
      await _rebuildLedger(txn, entries, allPayments);
    });
    if (myWorkerId != null && !importedWorkers.any((w) => w.id == myWorkerId)) {
      await setMyWorkerId(null);
    }
    await reloadAll();
  }
}

class WorkerTransaction {
  final DateTime date;
  final bool isCredit; // true = wage earned (adds to balance), false = payment (subtracts)
  final double amount;
  final String title;
  final String subtitle;
  final JournalEntry? journalEntry;
  final Payment? payment;

  WorkerTransaction({
    required this.date,
    required this.isCredit,
    required this.amount,
    required this.title,
    this.subtitle = '',
    this.journalEntry,
    this.payment,
  });
}



class WorkerAccounting { final double earned; final double paid; final double balance; final List<Map<String, dynamic>> transactions; const WorkerAccounting({required this.earned, required this.paid, required this.balance, required this.transactions}); }
class CompanyAccounting { final double totalWages; final double totalPayments; final double outstanding; const CompanyAccounting({required this.totalWages, required this.totalPayments, required this.outstanding}); }
