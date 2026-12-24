import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'dart:convert';

import 'package:kindbeamer/src/amazon/device_id.dart';
import 'package:kindbeamer/src/convert/markdown.dart';
import 'package:kindbeamer/src/state/documents.dart';
import 'package:kindbeamer/src/state/app_state.dart';
import 'package:kindbeamer/src/state/credentials_store.dart';

import 'support/fake_client.dart';

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kb_state');
  });

  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  AppState newState({MarkdownConversionFn? convertMarkdown}) => AppState(
    supportDir: tmp,
    store: CredentialsStore(tmp),
    convertMarkdown: convertMarkdown,
  );

  File write(String name) {
    final f = File('${tmp.path}/$name');
    f.writeAsBytesSync(List.filled(64, 0x43));
    return f;
  }

  test('the device identity is generated once and then reused', () async {
    final first = newState();
    await first.loadPrefs();
    expect(DeviceId.isValidSerial(first.deviceId.serial), isTrue);
    expect(first.deviceId.pid, DeviceId.pidFor(first.deviceId.serial));

    final stored =
        json.decode(await File('${tmp.path}/settings.json').readAsString())
            as Map<String, dynamic>;
    expect(stored['device_serial'], first.deviceId.serial);

    final second = newState();
    await second.loadPrefs();
    expect(second.deviceId.serial, first.deviceId.serial);
    expect(second.deviceId.pid, first.deviceId.pid);
  });

  test('a serial an older build wrote is replaced, not reused', () async {
    await File('${tmp.path}/settings.json').writeAsString(
      json.encode({
        'selected': <String>[],
        'archive': true,
        'device_serial': '0123456789ABCDEFGHIJKLMNOPQRSTUV',
      }),
    );
    final state = newState();
    await state.loadPrefs();
    expect(DeviceId.isValidSerial(state.deviceId.serial), isTrue);
    expect(state.deviceId.serial, isNot('0123456789ABCDEFGHIJKLMNOPQRSTUV'));
  });

  test('archive flag and device selection survive a restart', () async {
    final first = newState();
    await first.loadPrefs();
    first.setArchive(false);
    first.toggleDevice('SERIAL1', true);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final second = newState();
    await second.loadPrefs();
    expect(second.archive, isFalse);
    expect(second.selectedSerials, {'SERIAL1'});
  });

  test('the PDF layout chosen last is the default after a restart', () async {
    final first = newState();
    await first.loadPrefs();
    expect(first.pdfLayout, PdfLayout.original);
    first.setPdfLayout(PdfLayout.reformatted);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final second = newState();
    await second.loadPrefs();
    expect(second.pdfLayout, PdfLayout.reformatted);
  });

  test(
    'printed pages wait to be checked unless told to send right away',
    () async {
      final first = newState();
      await first.loadPrefs();
      expect(first.printAutoSend, isFalse);
      first.setPrintAutoSend(true);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // The Android print service reads this key from settings.json itself.
      final saved =
          json.decode(File('${tmp.path}/settings.json').readAsStringSync())
              as Map<String, dynamic>;
      expect(saved['print_auto_send'], isTrue);

      final second = newState();
      await second.loadPrefs();
      expect(second.printAutoSend, isTrue);
    },
  );

  test('only a PDF in the queue has a layout to choose', () {
    final state = newState();
    state.addFiles([write('book.epub').path]);
    expect(state.hasPdf, isFalse);
    state.addFiles([write('paper.pdf').path]);
    expect(state.hasPdf, isTrue);
  });

  test(
    'removing a document keeps the selection on the same document',
    () async {
      final state = newState();
      await state.loadPrefs();
      state.addFiles([
        write('a.pdf').path,
        write('b.pdf').path,
        write('c.pdf').path,
      ]);
      state.selectDoc(2);
      expect(state.selectedDoc!.name, 'c.pdf');

      state.removeDoc(0);
      expect(state.selectedDoc!.name, 'c.pdf');

      state.removeDoc(1);
      expect(state.docs, hasLength(1));
      expect(state.selectedDoc!.name, 'b.pdf');
    },
  );

  test('mixed drops report the files that were skipped', () async {
    final state = newState();
    await state.loadPrefs();
    state.addFiles([write('good.pdf').path, write('bad.exe').path]);
    expect(state.docs, hasLength(1));
    expect(state.notice, contains('Skipped 1 file'));
  });

  test('duplicate drops are ignored without a complaint', () async {
    final state = newState();
    await state.loadPrefs();
    final pdf = write('dup.pdf').path;
    state.addFiles([pdf]);
    state.clearNotice();
    state.addFiles([pdf]);
    expect(state.docs, hasLength(1));
    expect(state.notice, isNull);
  });

  test('markdown is converted before it can be sent', () async {
    final converted = File('${tmp.path}/notes.html')
      ..writeAsStringSync('<p>x</p>');
    var started = 0;
    Future<ConvertedDoc> fakeConvert(File source, Directory workDir) async {
      started++;
      await Future<void>.delayed(const Duration(milliseconds: 30));
      return ConvertedDoc(
        path: converted.path,
        format: DocFormat.forExtension('html')!,
        note: 'converted to HTML',
      );
    }

    final state = newState(convertMarkdown: fakeConvert);
    await state.loadPrefs();
    final md = File('${tmp.path}/notes.md')..writeAsStringSync('# Hello\n');
    state.addFiles([md.path]);

    final doc = state.docs.single;
    expect(doc.needsConversion, isTrue, reason: 'queued as Markdown');
    expect(state.canSend, isFalse, reason: 'not sendable while unconverted');

    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(started, 1);
    expect(doc.converting, isFalse);
    expect(doc.needsConversion, isFalse);
    expect(doc.format.inputFormat, 'HTML');
    expect(doc.uploadPath, converted.path);
    expect(doc.path, md.path, reason: 'original kept for the file name shown');
    expect(doc.conversionNote, 'converted to HTML');
  });

  test('a conversion that throws leaves the document unsendable', () async {
    Future<ConvertedDoc> failing(File source, Directory workDir) async =>
        throw const FileSystemException('no converter');

    final state = newState(convertMarkdown: failing);
    await state.loadPrefs();
    final md = File('${tmp.path}/bad.md')..writeAsStringSync('# Hello\n');
    state.addFiles([md.path]);
    await Future<void>.delayed(const Duration(milliseconds: 60));

    expect(state.docs.single.converting, isFalse);
    expect(state.docs.single.conversionNote, contains('could not convert'));
    expect(state.canSend, isFalse);
  });

  test('send is gated on a session, documents and a target device', () async {
    final state = newState();
    await state.loadPrefs();
    expect(state.canSend, isFalse);
    state.addFiles([write('x.pdf').path]);
    state.toggleDevice('SERIAL1', true);
    expect(state.signedIn, isFalse);
    expect(state.canSend, isFalse);
  });

  group('sending a queue', () {
    AppState ready(FakeStkClient client) {
      final state = AppState(
        supportDir: tmp,
        store: CredentialsStore(tmp),
        client: client,
      );
      state.selectedSerials = {'SERIAL1'};
      return state;
    }

    List<String> names(AppState state) =>
        state.docs.map((d) => d.name).toList();

    test('a retry after a failure does not send twice', () async {
      var offline = true;
      final client = FakeStkClient(
        onSend: (title) async {
          if (title == 'b' && offline) throw const SocketException('offline');
        },
      );
      final state = ready(client);
      state.addFiles([
        write('a.pdf').path,
        write('b.pdf').path,
        write('c.pdf').path,
      ]);
      state.selectDoc(2);

      expect(await state.send(), isFalse);
      expect(state.phase, SendPhase.error);
      expect(names(state), ['b.pdf', 'c.pdf'], reason: 'a was delivered');
      expect(state.selectedDoc!.name, 'c.pdf');
      expect(
        state.sendTrouble!.sentence,
        contains('1 delivered, 2 still waiting'),
      );

      offline = false;
      expect(await state.send(), isTrue);
      expect(client.sent, ['a', 'b', 'c']);
    });

    test('a failure of the first document claims no delivery', () async {
      final state = ready(
        FakeStkClient(failWith: const SocketException('offline')),
      );
      state.addFiles([write('a.pdf').path]);
      expect(await state.send(), isFalse);
      expect(state.sendTrouble!.sentence, 'The send did not go through.');
      expect(names(state), ['a.pdf']);
    });

    test('removing a delivered row while sending skips nothing', () async {
      late AppState state;
      final client = FakeStkClient(
        onSend: (title) async {
          if (title == 'b') state.removeDoc(0);
        },
      );
      state = ready(client);
      state.addFiles([
        write('a.pdf').path,
        write('b.pdf').path,
        write('c.pdf').path,
      ]);
      expect(await state.send(), isTrue);
      expect(client.sent, ['a', 'b', 'c']);
      expect(state.statusMessage, '3 documents delivered to 1 device.');
    });

    test('a waiting row removed while sending stays home', () async {
      late AppState state;
      final client = FakeStkClient(
        onSend: (title) async {
          if (title == 'a') state.removeDoc(1);
        },
      );
      state = ready(client);
      state.addFiles([write('a.pdf').path, write('b.pdf').path]);
      expect(await state.send(), isTrue);
      expect(client.sent, ['a']);
      expect(state.statusMessage, '1 document delivered to 1 device.');
    });

    test('the queue cannot be emptied from under a send', () async {
      late AppState state;
      final client = FakeStkClient(
        onSend: (title) async {
          if (title == 'a') state.clearDocs();
        },
      );
      state = ready(client);
      state.addFiles([write('a.pdf').path, write('b.pdf').path]);
      expect(await state.send(), isTrue);
      expect(client.sent, ['a', 'b']);
      expect(state.statusMessage, '2 documents delivered to 1 device.');
    });

    test('a file that arrives during a send waits for its own', () async {
      late AppState state;
      final client = FakeStkClient(
        onSend: (title) async {
          if (title == 'a') state.addFiles([write('late.pdf').path]);
        },
      );
      state = ready(client);
      state.addFiles([write('a.pdf').path, write('b.pdf').path]);
      expect(await state.send(), isTrue);
      expect(client.sent, ['a', 'b']);
      expect(names(state), ['late.pdf']);
      expect(state.selectedDoc!.name, 'late.pdf');
      expect(state.phase, SendPhase.idle, reason: 'done would close it');
      expect(state.notice, '2 documents delivered to 1 device.');
    });
  });

  test('removing a file mid-conversion still converts the next', () async {
    final state = newState(
      convertMarkdown: (source, workDir) async {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final out = File('${source.path}.html')..writeAsStringSync('<p>x</p>');
        return ConvertedDoc(
          path: out.path,
          format: DocFormat.forExtension('html')!,
          note: 'converted to HTML',
        );
      },
    );
    await state.loadPrefs();
    state.addFiles([write('a.md').path, write('b.md').path]);
    state.removeDoc(0);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(state.docs.single.name, 'b.md');
    expect(state.docs.single.needsConversion, isFalse);
  });
}
