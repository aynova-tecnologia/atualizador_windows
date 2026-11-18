param(
    [Parameter(Mandatory = $true)][int]$ProcessoId,
    [Parameter(Mandatory = $true)][int]$Build,
    [Parameter(Mandatory = $true)][string]$Zip,
    [Parameter(Mandatory = $true)][string]$Instalacao,
    [Parameter(Mandatory = $true)][string]$Exe,
    [switch]$Preparada
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem

[Environment]::CurrentDirectory = $Instalacao
Set-Location -LiteralPath $Instalacao

$app = Join-Path $Instalacao 'app'
$anterior = Join-Path $Instalacao 'anterior'
$proxima = Join-Path $Instalacao 'proxima'
$registroDeFalha = Join-Path $Instalacao 'falha.json'
$log = Join-Path $Instalacao 'atualizador.log'
$registroPendente = Join-Path $Instalacao 'pendente.json'
$sinalDePronto = Join-Path $Instalacao 'pronto.json'
$trava = $null

function Registrar([string]$mensagem) {
    "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $mensagem" | Add-Content -LiteralPath $log
}

function ComRetentativa([scriptblock]$acao) {
    for ($tentativa = 1; $tentativa -le 20; $tentativa++) {
        try { & $acao; return }
        catch {
            if ($tentativa -eq 20) { throw }
            Start-Sleep -Milliseconds 500
        }
    }
}

Remove-Item -LiteralPath $registroPendente -Force -ErrorAction SilentlyContinue
# O app fica aberto mostrando "Reiniciando" ate este aviso; so entao ele fecha.
@{ pid = $ProcessoId; build = $Build } | ConvertTo-Json | Set-Content -LiteralPath $sinalDePronto

try {
    Registrar "inicio: build $Build, processo $ProcessoId"
    Wait-Process -Id $ProcessoId -Timeout 60 -ErrorAction SilentlyContinue
    if (Get-Process -Id $ProcessoId -ErrorAction SilentlyContinue) { throw 'o app nao fechou em 60 segundos' }

    # Mesma trava que o runner (windows/runner/main.cpp) confere ao abrir: um
    # clique no atalho durante a troca sai sem abrir a pasta app antiga.
    $trava = New-Object System.Threading.Mutex($false, "Local\Agrosepac-$($Exe.ToLowerInvariant())")

    $outraInstancia = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($app, [StringComparison]::OrdinalIgnoreCase) }
    if ($outraInstancia) { throw 'outra janela do app continua aberta; feche todas e abra de novo' }

    if (-not $Preparada) {
        if (Test-Path -LiteralPath $proxima) { ComRetentativa { Remove-Item -LiteralPath $proxima -Recurse -Force } }
        [System.IO.Compression.ZipFile]::ExtractToDirectory($Zip, $proxima)
    }
    if (-not (Test-Path -LiteralPath (Join-Path $proxima $Exe))) { throw "o pacote nao contem $Exe" }

    if (Test-Path -LiteralPath $anterior) { ComRetentativa { Remove-Item -LiteralPath $anterior -Recurse -Force } }
    ComRetentativa { Rename-Item -LiteralPath $app -NewName 'anterior' }
    try {
        ComRetentativa { Rename-Item -LiteralPath $proxima -NewName 'app' }
    }
    catch {
        Rename-Item -LiteralPath $anterior -NewName 'app'
        throw
    }

    if (Test-Path -LiteralPath $registroDeFalha) { Remove-Item -LiteralPath $registroDeFalha -Force }
    Remove-Item -LiteralPath $Zip -Force -ErrorAction SilentlyContinue
    Registrar "troca concluida: build $Build"
    # Mesmo caminho de exe, icone novo: sem limpar o cache de icones do Windows a
    # barra de tarefas e o atalho seguem mostrando o antigo.
    try { Start-Process -FilePath 'ie4uinit.exe' -ArgumentList '-show' -NoNewWindow -Wait -ErrorAction SilentlyContinue } catch {}
}
catch {
    $erro = "$_"
    Registrar "falha: $erro"
    @{ build = $Build; erro = $erro } | ConvertTo-Json | Set-Content -LiteralPath $registroDeFalha
}
finally {
    Remove-Item -LiteralPath $sinalDePronto -Force -ErrorAction SilentlyContinue
    # Solta a trava antes de abrir o app, senao ele se fecha achando que ja ha outro aberto.
    if ($trava) { $trava.Dispose() }
}

Start-Process -FilePath (Join-Path $app $Exe) -WorkingDirectory $app
