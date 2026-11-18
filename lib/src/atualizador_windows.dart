import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'configuracao_atualizacao.dart';
import 'manifesto.dart';

class FalhaAoAtualizar implements Exception {
  final String mensagem;

  const FalhaAoAtualizar(this.mensagem);

  @override
  String toString() => mensagem;
}

typedef AoReiniciar = void Function();

typedef DispararScript = Future<void> Function(
  List<String> argumentos,
  String pastaDeTrabalho,
);

const kMensagemAtualizadorNaoRespondeu =
    'O atualizador não respondeu. Ele pode ter sido bloqueado pelo antivírus '
    'ou por uma política do Windows. Avise a TI.';

class AtualizadorWindows {
  final ConfiguracaoAtualizacao configuracao;
  final Duration tempoLimiteDaRede;
  final Duration tempoLimiteDoScript;
  final AoReiniciar aoReiniciar;
  final DispararScript dispararScript;

  AtualizadorWindows({
    required this.configuracao,
    this.tempoLimiteDaRede = const Duration(seconds: 10),
    this.tempoLimiteDoScript = const Duration(seconds: 30),
    AoReiniciar? aoReiniciar,
    DispararScript? dispararScript,
  })  : aoReiniciar = aoReiniciar ?? (() => exit(0)),
        dispararScript = dispararScript ?? _dispararPeloCmd;

  factory AtualizadorWindows.doBuild() =>
      AtualizadorWindows(configuracao: ConfiguracaoAtualizacao.doBuild());

  bool get ativo => configuracao.ativa;

  Future<Manifesto?> versaoNova() async {
    if (!ativo) return null;
    try {
      final arquivo = File(
        p.join(configuracao.pastaPublicacao, 'versao.json'),
      );
      final texto = await arquivo.readAsString().timeout(tempoLimiteDaRede);
      final manifesto = Manifesto.fromJson(
        jsonDecode(texto) as Map<String, dynamic>,
      );
      return manifesto.build > configuracao.buildAtual ? manifesto : null;
    } catch (e) {
      debugPrint('Consulta de versao do Windows falhou: $e');
      return null;
    }
  }

  bool jaFalhouCom(Manifesto manifesto) {
    final registro = configuracao.instalacao?.registroDeFalha;
    if (registro == null || !registro.existsSync()) return false;
    try {
      final json = jsonDecode(registro.readAsStringSync()) as Map;
      return json['build'] == manifesto.build;
    } catch (_) {
      return false;
    }
  }

  String? ultimaFalha() {
    final registro = configuracao.instalacao?.registroDeFalha;
    if (registro == null || !registro.existsSync()) return null;
    try {
      final json = jsonDecode(registro.readAsStringSync()) as Map;
      return json['erro'] as String?;
    } catch (_) {
      return null;
    }
  }

  bool scriptNaoRodouPara(Manifesto manifesto) {
    final instalacao = configuracao.instalacao;
    if (instalacao == null) return false;
    if (!instalacao.registroPendente.existsSync()) return false;
    if (instalacao.registroDeFalha.existsSync()) return false;
    try {
      final json =
          jsonDecode(instalacao.registroPendente.readAsStringSync()) as Map;
      return json['build'] == manifesto.build;
    } catch (_) {
      return false;
    }
  }

  void esquecerFalha() {
    final instalacao = configuracao.instalacao;
    if (instalacao == null) return;
    for (final registro in [
      instalacao.registroDeFalha,
      instalacao.registroPendente,
    ]) {
      if (registro.existsSync()) registro.deleteSync();
    }
  }

  void registrar(String mensagem) {
    try {
      configuracao.instalacao?.log.writeAsStringSync(
        '${DateTime.now().toIso8601String()} app: $mensagem\r\n',
        mode: FileMode.append,
      );
    } catch (_) {}
  }

  Future<File> baixar(
    Manifesto manifesto, {
    void Function(double fracao)? progresso,
  }) async {
    final instalacao = configuracao.instalacao!;
    final origem = File(p.join(configuracao.pastaPublicacao, manifesto.zip));
    final destino = File(p.join(instalacao.download.path, manifesto.zip));
    try {
      await instalacao.download.create(recursive: true);
      final total = await origem.length();
      var copiado = 0;
      final saida = destino.openWrite();
      await for (final pedaco in origem.openRead()) {
        saida.add(pedaco);
        copiado += pedaco.length;
        progresso?.call(total == 0 ? 1 : copiado / total);
      }
      await saida.close();
    } on FileSystemException catch (e) {
      throw FalhaAoAtualizar(
          'Não foi possível copiar a versão nova: ${e.message}');
    }
    final hash = (await sha256.bind(destino.openRead()).first).toString();
    if (hash != manifesto.sha256) {
      await destino.delete();
      throw const FalhaAoAtualizar(
        'O arquivo da versão nova chegou corrompido (hash diferente do publicado).',
      );
    }
    return destino;
  }

  /// Descompacta a versão nova em `proxima` com o app aberto. É a parte lenta
  /// da troca; feita aqui, o app só fecha quando a pasta já está pronta, e a
  /// janela some por poucos segundos em vez de dezenas.
  Future<Directory> preparar(
    Manifesto manifesto,
    File zip, {
    void Function(double fracao)? progresso,
  }) async {
    final instalacao = configuracao.instalacao!;
    final destino = instalacao.proxima;
    try {
      if (await destino.exists()) await destino.delete(recursive: true);
    } on FileSystemException catch (e) {
      throw FalhaAoAtualizar(
          'Não foi possível limpar a pasta da versão nova: ${e.message}');
    }
    final erro = await _descompactarEmOutroIsolate(
      zip.path,
      destino.path,
      progresso,
    );
    if (erro != null) {
      throw FalhaAoAtualizar('Não foi possível abrir a versão nova: $erro');
    }
    if (!File(p.join(destino.path, manifesto.exe)).existsSync()) {
      throw FalhaAoAtualizar(
          'O pacote da versão nova não contém ${manifesto.exe}.');
    }
    return destino;
  }

  Future<void> trocarEReiniciar(Manifesto manifesto, File zip) async {
    final instalacao = configuracao.instalacao!;
    final embutido = instalacao.scriptEmbutido();
    if (!embutido.existsSync()) {
      throw const FalhaAoAtualizar('O script de atualização não veio no app.');
    }
    await instalacao.download.create(recursive: true);
    await embutido.copy(instalacao.script.path);
    if (instalacao.pronto.existsSync()) instalacao.pronto.deleteSync();
    final preparada =
        File(p.join(instalacao.proxima.path, instalacao.exe)).existsSync();
    instalacao.registroPendente.writeAsStringSync(
      jsonEncode({
        'build': manifesto.build,
        'em': DateTime.now().toIso8601String(),
      }),
    );
    registrar('disparando o atualizador para o build ${manifesto.build}');
    try {
      await dispararScript([
        '-File',
        instalacao.script.path,
        '-ProcessoId',
        '$pid',
        '-Build',
        '${manifesto.build}',
        '-Zip',
        zip.path,
        '-Instalacao',
        instalacao.raiz.path,
        '-Exe',
        instalacao.exe,
        if (preparada) '-Preparada',
      ], instalacao.raiz.path);
    } on ProcessException catch (e) {
      _apagarSePuder(instalacao.registroPendente);
      registrar('o Windows recusou iniciar o atualizador: ${e.message}');
      throw FalhaAoAtualizar(
        'O Windows não deixou iniciar o atualizador: ${e.message}',
      );
    }
    if (!await _scriptAvisouQueEstaPronto(instalacao.pronto)) {
      _apagarSePuder(instalacao.registroPendente);
      registrar(
        'o atualizador nao respondeu em ${tempoLimiteDoScript.inSeconds} s; '
        'o app continua aberto',
      );
      throw const FalhaAoAtualizar(kMensagemAtualizadorNaoRespondeu);
    }
    aoReiniciar();
  }

  /// O script grava `pronto.json` com o nosso PID assim que sobe. Até lá o
  /// app fica aberto, mostrando "Reiniciando": o PowerShell às vezes demora a
  /// subir, e fechar antes deixava a pessoa sem janela nenhuma.
  Future<bool> _scriptAvisouQueEstaPronto(File sinal) async {
    final limite = DateTime.now().add(tempoLimiteDoScript);
    while (DateTime.now().isBefore(limite)) {
      if (sinal.existsSync()) {
        try {
          final json = jsonDecode(sinal.readAsStringSync()) as Map;
          if (json['pid'] == pid) return true;
        } catch (_) {}
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return false;
  }

  void _apagarSePuder(File arquivo) {
    try {
      if (arquivo.existsSync()) arquivo.deleteSync();
    } catch (_) {}
  }
}

Future<void> _dispararPeloCmd(
  List<String> argumentos,
  String pastaDeTrabalho,
) async {
  await Process.start(
    'cmd.exe',
    [
      '/c',
      'start',
      '',
      '/min',
      'powershell.exe',
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-WindowStyle',
      'Hidden',
      ...argumentos,
    ],
    workingDirectory: pastaDeTrabalho,
    mode: ProcessStartMode.detached,
  );
}

/// Devolve a mensagem de erro, ou null quando tudo foi extraído. A extração
/// roda em outro isolate para a barra de progresso continuar andando.
Future<String?> _descompactarEmOutroIsolate(
  String zip,
  String destino,
  void Function(double fracao)? progresso,
) async {
  final porta = ReceivePort();
  final resultado = Completer<String?>();
  porta.listen((mensagem) {
    if (mensagem is double) {
      progresso?.call(mensagem);
    } else if (!resultado.isCompleted) {
      resultado.complete(switch (mensagem) {
        true => null,
        String erro => erro,
        List erro => '${erro.first}',
        _ => 'a extração foi interrompida',
      });
    }
  });
  try {
    await Isolate.spawn(
      _descompactar,
      (zip, destino, porta.sendPort),
      onError: porta.sendPort,
      onExit: porta.sendPort,
    );
    return await resultado.future;
  } finally {
    porta.close();
  }
}

void _descompactar((String, String, SendPort) pedido) {
  final (zip, destino, resposta) = pedido;
  try {
    final raiz = p.canonicalize(destino);
    Directory(destino).createSync(recursive: true);
    final entrada = InputFileStream(zip);
    try {
      final arquivos = ZipDecoder().decodeStream(entrada);
      final total = arquivos.length;
      var feitos = 0;
      var ultimoPorcento = -1;
      for (final arquivo in arquivos) {
        final caminho = p.join(destino, p.normalize(arquivo.name));
        if (!p.isWithin(raiz, p.canonicalize(caminho))) {
          throw FormatException(
              'o pacote tenta gravar fora da pasta: ${arquivo.name}');
        }
        if (arquivo.isFile) {
          File(caminho).parent.createSync(recursive: true);
          final saida = OutputFileStream(caminho);
          try {
            arquivo.writeContent(saida);
          } finally {
            saida.closeSync();
          }
        } else {
          Directory(caminho).createSync(recursive: true);
        }
        feitos++;
        final porcento = feitos * 100 ~/ total;
        if (porcento != ultimoPorcento) {
          ultimoPorcento = porcento;
          resposta.send(feitos / total);
        }
      }
    } finally {
      entrada.closeSync();
    }
    resposta.send(true);
  } catch (e) {
    resposta.send('$e');
  }
}
