# atualizador_windows

Atualizacao automatica dos apps Flutter da Agrosepac no Windows. O CI publica cada build numa pasta de rede, com um `versao.json`; o app confere essa pasta, baixa a versao nova, confere o hash e descompacta em `proxima` ainda aberto. No Reiniciar, o app espera o script avisar (`pronto.json`) e so entao fecha; o script troca a pasta do programa segurando a trava `Local\Agrosepac-<exe em minusculas>` e abre a versao nova.

Janela unica: o runner da app cria a mesma trava no `main.cpp` e, se ela ja existe, traz a janela aberta para frente e sai. Sem isso no runner, o script continua funcionando, so nao impede a segunda janela.

- `AtualizacaoWindowsHost`: envolve o app no `MaterialApp.builder`.
- `pastaDeDadosDoApp`: pasta de dados fora da pasta do programa, separada entre teste e producao.
- `scripts/`: `atualizador.ps1` (troca), `instalar.ps1` e `instalar.cmd` (instalacao inicial em cada PC).

So age em build com `--dart-define=APP_BUILD` e `--dart-define=PASTA_ATUALIZACAO`, rodando de uma instalacao feita pelo `instalar.cmd`. Fora disso, o app abre normalmente.

A regra completa, as decisoes e o roteiro para ligar numa app estao no vault: *Atualizacao Windows - Arquitetura* e *Atualizacao Windows - Adicionar uma app*.
