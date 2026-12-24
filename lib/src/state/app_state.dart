import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../amazon/client.dart';
import '../amazon/device_id.dart';
import '../convert/markdown.dart';
import '../amazon/models.dart';
import '../amazon/oauth.dart';
import '../platform/intake.dart';
import 'credentials_store.dart';
import 'documents.dart';

enum SendPhase { idle, sending, done, error }

/// Paper, night, or whatever the desk is doing. Persisted with the rest of the
/// label's defaults.
enum Appearance { auto, paper, night }

/// How a PDF reaches the Kindle: its own pages as they are, or reflowed by the
/// service into a Kindle book whose text follows the reader's font size. Only
/// PDFs have the choice; every other format is converted regardless.
enum PdfLayout {
  original('Original PDF formatting'),
  reformatted('Reformatted for your Kindle');

  const PdfLayout(this.label);

  final String label;
}

/// A failure the label has to explain, in three parts: what happened in the
/// app's own words, what to do about it, and the raw text a bug report needs.
/// Nothing that reaches the window is a stack trace unless the reader asks.
class Trouble {
  const Trouble({
    required this.sentence,
    required this.recovery,
    required this.detail,
    required this.needsSignIn,
  });

  final String sentence;
  final String recovery;
  final String detail;

  /// Amazon has stopped accepting this installation's registration, so the
  /// recovery is a fresh sign-in rather than another attempt.
  final bool needsSignIn;

  static bool _rejected(Object error) =>
      error is ApiError && error.isRegistrationRejected;

  factory Trouble.listing(Object error) => _rejected(error)
      ? Trouble(
          sentence:
              'Amazon no longer accepts this installation\'s registration.',
          recovery:
              'Sign in again to register this computer afresh. Your devices '
              'and the documents already on them are untouched.',
          detail: '$error',
          needsSignIn: true,
        )
      : Trouble(
          sentence: 'Could not reach Amazon to list your devices.',
          recovery: 'Check the connection, then try again.',
          detail: '$error',
          needsSignIn: false,
        );

  /// [delivered] and [waiting] count the queue around the failure: a send of
  /// several documents can stop halfway, and the reader has to know which.
  factory Trouble.sending(Object error, {int delivered = 0, int waiting = 0}) =>
      _rejected(error)
      ? Trouble(
          sentence:
              'Amazon refused the send: this installation is no longer '
              'registered.',
          recovery:
              'Sign in again, then send. '
              '${delivered == 0 ? 'Nothing was delivered.' : '$delivered already delivered, $waiting still waiting.'}',
          detail: '$error',
          needsSignIn: true,
        )
      : Trouble(
          sentence: delivered == 0
              ? 'The send did not go through.'
              : 'The send stopped halfway: $delivered delivered, '
                    '$waiting still waiting.',
          recovery: delivered == 0
              ? 'Check the connection, then try again.'
              : 'Check the connection, then send the rest.',
          detail: '$error',
          needsSignIn: false,
        );
}

class AppState extends ChangeNotifier {
  AppState({
    required this.supportDir,
    required CredentialsStore store,
    StkClient? client,
    MarkdownConversionFn? convertMarkdown,
  }) : _store = store,
       _client = client,
       _convertMarkdown = convertMarkdown ?? MarkdownConverter.convert;

  final Directory supportDir;
  final CredentialsStore _store;

  /// Injectable so tests need not depend on the machine's toolchain.
  final MarkdownConversionFn _convertMarkdown;

  CredentialsBackend get credentialsBackend => _store.backend;
  StkClient? _client;

  List<OwnedDevice> devices = [];

  /// The device list is fetched, not instant: the label draws lanes, a wait or
  /// a failure from these two rather than leaving an empty box to guess at.
  bool devicesLoading = false;
  Trouble? deviceTrouble;
  Trouble? sendTrouble;
  Set<String> selectedSerials = {};
  bool archive = true;

  /// The last layout chosen, kept as the default for the next PDF.
  PdfLayout pdfLayout = PdfLayout.original;

  final List<DocItem> docs = [];
  int selectedIndex = -1;

  SendPhase phase = SendPhase.idle;
  String statusMessage = '';
  String? notice;

  /// How far the whole queue has gone, 0..1 — what the postmark's rim and the
  /// rule above the franking row are drawn from.
  double progress = 0;

  /// Whether a delivered send takes the window with it. On by default: the
  /// common case is Open With, send, get back to what you were reading.
  bool closeOnSuccess = true;

  Appearance appearance = Appearance.auto;

  /// Android: whether a page printed to KindBeamer goes straight to the ticked
  /// Kindles (the print service sends it in the background) rather than
  /// waiting in the window. Off by default, so nothing is sent unseen until
  /// asked for. The print service reads this key from settings.json itself.
  bool printAutoSend = false;

  /// This installation's device identity. Generated once and kept, so signing
  /// in again replaces this machine's entry in the account's device list rather
  /// than adding another — and so a second machine keeps its own.
  DeviceId deviceId = DeviceId.generate();

  OAuth2? _pendingOAuth;

  StkClient? get client => _client;
  bool get signedIn => _client != null;
  String get accountName => _client?.accountName ?? '';

  DocItem? get selectedDoc => selectedIndex >= 0 && selectedIndex < docs.length
      ? docs[selectedIndex]
      : null;

  bool get converting => docs.any((d) => d.converting);

  /// Whether anything in the queue goes out as a PDF, and so has a layout.
  bool get hasPdf => docs.any((d) => d.format.isPdf);

  bool get canSend =>
      signedIn &&
      docs.isNotEmpty &&
      selectedSerials.isNotEmpty &&
      phase != SendPhase.sending &&
      !converting &&
      !docs.any((d) => d.needsConversion);

  File get _prefsFile => File(p.join(supportDir.path, 'settings.json'));

  Future<void> loadPrefs() async {
    try {
      if (await _prefsFile.exists()) {
        final m =
            json.decode(await _prefsFile.readAsString())
                as Map<String, dynamic>;
        selectedSerials = ((m['selected'] as List?) ?? [])
            .cast<String>()
            .toSet();
        archive = m['archive'] as bool? ?? true;
        pdfLayout = PdfLayout.values.firstWhere(
          (l) => l.name == (m['pdf_layout'] as String? ?? ''),
          orElse: () => PdfLayout.original,
        );
        closeOnSuccess = m['close_on_success'] as bool? ?? true;
        printAutoSend = m['print_auto_send'] as bool? ?? false;
        appearance = Appearance.values.firstWhere(
          (a) => a.name == (m['appearance'] as String? ?? ''),
          orElse: () => Appearance.auto,
        );
        final stored = m['device_serial'] as String? ?? '';
        if (DeviceId.isValidSerial(stored)) {
          deviceId = DeviceId.forSerial(stored);
        }
      }
    } catch (_) {}
    await _savePrefs();
    notifyListeners();
  }

  Future<void> _savePrefs() async {
    try {
      await supportDir.create(recursive: true);
      await _prefsFile.writeAsString(
        json.encode({
          'selected': selectedSerials.toList(),
          'archive': archive,
          'pdf_layout': pdfLayout.name,
          'close_on_success': closeOnSuccess,
          'print_auto_send': printAutoSend,
          'appearance': appearance.name,
          'device_serial': deviceId.serial,
        }),
      );
    } catch (_) {}
  }

  void addFiles(List<String> paths) {
    if (paths.any(Intake.isPrinted)) unawaited(_printedArrived());
    final items = Ingest.itemsFor(paths);
    final skipped = Ingest.unsupported(paths).length;
    if (items.isEmpty) {
      if (paths.isNotEmpty) {
        notice =
            'Unsupported file type. Drop PDF, EPUB or other Kindle documents.';
        notifyListeners();
      }
      return;
    }
    for (final item in items) {
      if (docs.any((d) => d.path == item.path)) continue;
      docs.add(item);
    }
    if (skipped > 0) {
      notice = skipped == 1
          ? 'Skipped 1 file with an unsupported format.'
          : 'Skipped $skipped files with unsupported formats.';
    }
    if (selectedIndex < 0) selectedIndex = 0;
    if (phase != SendPhase.sending) {
      phase = SendPhase.idle;
      statusMessage = '';
      progress = 0;
      sendTrouble = null;
    }
    notifyListeners();
    unawaited(_convertPending());
  }

  /// Markdown has no input format on the service, so it is turned into a PDF
  /// (or HTML, where no converter exists) as soon as it lands in the queue —
  /// that way the format banner and the size shown are the ones really sent.
  Future<void> _convertPending() async {
    // A copy: rows come and go while a converter runs.
    for (final doc in docs.toList()) {
      if (!doc.needsConversion || doc.converting || !docs.contains(doc)) {
        continue;
      }
      doc.converting = true;
      notifyListeners();
      try {
        final result = await _convertMarkdown(File(doc.path), supportDir);
        doc.uploadPath = result.path;
        doc.format = result.format;
        doc.size = await File(result.path).length();
        doc.conversionNote = result.note;
      } catch (e) {
        doc.conversionNote = 'could not convert: $e';
      } finally {
        doc.converting = false;
        notifyListeners();
      }
    }
  }

  /// The first printed page to reach the window is the moment to ask for the
  /// notification that brings the next one here: Android will not let the
  /// printer open the app itself, and the printer is often switched on
  /// without ever visiting the settings that would have asked.
  Future<void> _printedArrived() async {
    if (await Intake.requestNotifications(once: true)) {
      notice =
          'Allow notifications, and the next page you print opens KindBeamer '
          'from its notification.';
      notifyListeners();
    }
  }

  void selectDoc(int i) {
    selectedIndex = i;
    notifyListeners();
  }

  void removeDoc(int i) {
    docs.removeAt(i);
    if (i < selectedIndex) selectedIndex--;
    if (selectedIndex >= docs.length) selectedIndex = docs.length - 1;
    notifyListeners();
  }

  void clearDocs() {
    // The queue under a send in progress is not cleared: it would drop the
    // waiting documents while the window reports them delivered.
    if (phase == SendPhase.sending) return;
    docs.clear();
    selectedIndex = -1;
    phase = SendPhase.idle;
    statusMessage = '';
    sendTrouble = null;
    notifyListeners();
  }

  void setArchive(bool v) {
    archive = v;
    _savePrefs();
    notifyListeners();
  }

  void setPrintAutoSend(bool v) {
    printAutoSend = v;
    _savePrefs();
    notifyListeners();
  }

  void setPdfLayout(PdfLayout v) {
    pdfLayout = v;
    _savePrefs();
    notifyListeners();
  }

  void setCloseOnSuccess(bool v) {
    closeOnSuccess = v;
    _savePrefs();
    notifyListeners();
  }

  void setAppearance(Appearance v) {
    appearance = v;
    _savePrefs();
    notifyListeners();
  }

  /// One key ticks or clears the whole field; the printed count says which.
  void setAllDevices(bool on) {
    selectedSerials = on
        ? devices.map((d) => d.deviceSerialNumber).toSet()
        : <String>{};
    _savePrefs();
    notifyListeners();
  }

  void toggleDevice(String serial, bool? on) {
    if (on ?? false) {
      selectedSerials.add(serial);
    } else {
      selectedSerials.remove(serial);
    }
    _savePrefs();
    notifyListeners();
  }

  void clearNotice() {
    notice = null;
    notifyListeners();
  }

  Future<void> refreshFromPlatform() async {
    final pending = await Intake.takePending();
    if (pending.isNotEmpty) addFiles(pending);
  }

  String beginLogin() {
    _pendingOAuth = OAuth2();
    return _pendingOAuth!.signinUrl;
  }

  Future<bool> completeLogin(String redirectUrl) async {
    final oauth = _pendingOAuth;
    if (oauth == null) return false;
    try {
      final info = await oauth.complete(redirectUrl, device: deviceId);
      _client = StkClient(info);
      await _store.save(_client!);
      await refreshDevices();
      notifyListeners();
      return true;
    } catch (e) {
      notice = 'Sign-in failed: $e';
      notifyListeners();
      return false;
    }
  }

  Future<void> restoreSession() async {
    _client = await _store.load();
    if (_client != null) {
      await refreshDevices();
    }
    notifyListeners();
  }

  Future<void> refreshDevices() async {
    final c = _client;
    if (c == null) return;
    devicesLoading = true;
    deviceTrouble = null;
    notifyListeners();
    try {
      devices = await c.getOwnedDevices();
      final known = devices.map((d) => d.deviceSerialNumber).toSet();
      selectedSerials.removeWhere((s) => !known.contains(s));
      if (selectedSerials.isEmpty && devices.isNotEmpty) {
        selectedSerials = {devices.first.deviceSerialNumber};
        _savePrefs();
      }
      statusMessage = '';
    } catch (e) {
      deviceTrouble = Trouble.listing(e);
    } finally {
      devicesLoading = false;
      notifyListeners();
    }
  }

  Future<void> signOut() async {
    final c = _client;
    _client = null;
    devices = [];
    selectedSerials = {};
    await _store.clear();
    if (c != null) {
      try {
        await c.logout();
      } catch (_) {}
    }
    notifyListeners();
  }

  static String _plural(int n, String noun) =>
      n == 1 ? '1 $noun' : '$n ${noun}s';

  Future<bool> send() async {
    final c = _client;
    if (!canSend || c == null) return false;
    phase = SendPhase.sending;
    progress = 0;
    sendTrouble = null;
    notifyListeners();
    final targets = selectedSerials.toList();
    // What was in the queue when Send was pressed. The queue itself stays
    // live: a row removed meanwhile is not sent, a file that arrives waits.
    final queue = docs.toList();
    final delivered = <DocItem>[];
    final count = queue.length;
    for (var i = 0; i < count; i++) {
      final doc = queue[i];
      if (!docs.contains(doc)) continue;
      statusMessage = 'Sending ${doc.name} (${i + 1} of $count)';
      progress = i / count;
      notifyListeners();
      var lastPct = -1;
      try {
        await c.sendFile(
          File(doc.uploadPath),
          targets,
          author: doc.effectiveAuthor,
          title: doc.effectiveTitle,
          format: doc.format.inputFormat,
          archive: archive,
          forceConvert: doc.format.isPdf
              ? pdfLayout == PdfLayout.reformatted
              : null,
          onProgress: (sent, total) {
            if (total <= 0) return;
            final pct = (sent * 100 / total).clamp(0, 100).round();
            if (pct == lastPct) return;
            lastPct = pct;
            progress = (i + pct / 100) / count;
            statusMessage = 'Sending ${doc.name} (${i + 1} of $count) — $pct%';
            notifyListeners();
          },
        );
      } catch (e) {
        // What is on the Kindle leaves the queue, so sending again never
        // delivers it twice.
        _dropDelivered(delivered);
        phase = SendPhase.error;
        sendTrouble = Trouble.sending(
          e,
          delivered: delivered.length,
          waiting: docs.length,
        );
        statusMessage = sendTrouble!.sentence;
        notifyListeners();
        return false;
      }
      delivered.add(doc);
    }
    _dropDelivered(delivered);
    final report =
        '${_plural(delivered.length, 'document')} delivered to '
        '${_plural(targets.length, 'device')}.';
    if (docs.isEmpty) {
      phase = SendPhase.done;
      progress = 1;
      statusMessage = report;
    } else {
      // Files arrived during the send. Done would close the window on them.
      phase = SendPhase.idle;
      progress = 0;
      statusMessage = '';
      notice = report;
    }
    notifyListeners();
    return true;
  }

  void _dropDelivered(List<DocItem> delivered) {
    final kept = selectedDoc;
    docs.removeWhere(delivered.contains);
    selectedIndex = kept == null ? -1 : docs.indexOf(kept);
    if (selectedIndex < 0 && docs.isNotEmpty) selectedIndex = 0;
  }
}
