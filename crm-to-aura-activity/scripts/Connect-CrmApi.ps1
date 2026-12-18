#requires -Version 7.4
[CmdletBinding()]
param(
    [ValidateSet('Probe', 'Serve', 'Call', 'Tls')][string]$Mode = 'Probe',
    [string]$CaFile = 'C:/Users/aksya/Documents/ChatGPT/CRM/.local/work/corporate-https-root-ca.crt',
    [ValidateRange(1, [int]::MaxValue)][int]$ActivityId = 1260
)

$ErrorActionPreference = 'Stop'
$crmOrigin = [Uri]'https://projects-crm.comp.ot'
$pipeName = 'DirectumProjectsCrmApi'
$utf8 = [Text.UTF8Encoding]::new($false)
$pipeOption = [IO.Pipes.PipeOptions]::CurrentUserOnly -bor [IO.Pipes.PipeOptions]::Asynchronous
$resultFile = Join-Path (Split-Path -Parent $CaFile) 'crm-api-probe.json'

function New-CrmClient {
    $handler = [Net.Http.SocketsHttpHandler]::new()
    $handler.AllowAutoRedirect = $false
    $handler.UseProxy = $false
    $handler.CookieContainer = [Net.CookieContainer]::new()
    $chain = [Security.Cryptography.X509Certificates.X509ChainPolicy]::new()
    $chain.TrustMode = [Security.Cryptography.X509Certificates.X509ChainTrustMode]::CustomRootTrust
    $chain.RevocationMode = $handler.SslOptions.CertificateRevocationCheckMode
    $chain.CustomTrustStore.ImportFromPemFile((Resolve-Path -LiteralPath $CaFile).Path)
    if ($chain.CustomTrustStore.Count -eq 0) { throw 'В файле CA отсутствует сертификат.' }
    [void]$chain.ApplicationPolicy.Add([Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.1'))
    $handler.SslOptions.CertificateChainPolicy = $chain
    $httpClient = [Net.Http.HttpClient]::new($handler)
    $httpClient.Timeout = [TimeSpan]::FromSeconds(25)
    $httpClient
}

function Invoke-CrmRequest([string]$Method, [string]$Path, $Body) {
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($Method), [Uri]::new($crmOrigin, $Path))
    try {
        $request.Headers.Add('X-CRM-Request', '1')
        if ($null -ne $Body) {
            $request.Content = [Net.Http.StringContent]::new(
                (ConvertTo-Json -InputObject $Body -Depth 20 -Compress), $utf8, 'application/json')
        }
        $response = $http.Send($request)
        try {
            $type = $response.Content.Headers.ContentType.MediaType
            $code = [int]$response.StatusCode
            if ($type -eq 'application/json') {
                $data = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json -AsHashtable
                return @{status = $code; data = $data}
            }
            if ($code -eq 200 -and $Method -ceq 'GET' -and $Path -cmatch '^/api/files/[1-9][0-9]*$') {
                $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
                return @{status = $code; base64 = [Convert]::ToBase64String($bytes)}
            }
            return @{status = $code}
        } finally { $response.Dispose() }
    } finally { $request.Dispose() }
}

function Confirm-ProbeStatus($Response, [int]$Expected) {
    if ($Response.status -ne $Expected) {
        throw "Получен HTTP $($Response.status), ожидался HTTP $Expected."
    }
}

function Test-CrmAccess {
    $probe.stage = 'read_activity'
    $activityPath = "/api/activities/$ActivityId"
    $activity = Invoke-CrmRequest GET $activityPath
    $probe.activity_get = $activity.status
    Confirm-ProbeStatus $activity 200
    if ($activity.data.id -ne $ActivityId -or $activity.data.client_id -lt 1) {
        throw 'Некорректный ответ при чтении активности.'
    }
    $clientPath = '/api/clients/' + $activity.data.client_id
    $probe.stage = 'read_client'
    $client = Invoke-CrmRequest GET $clientPath
    $probe.client_get = $client.status
    Confirm-ProbeStatus $client 200
    $version = $client.data.client.version
    if ($client.data.client.id -ne $activity.data.client_id -or $version -lt 1) {
        throw 'Некорректный ответ при чтении запроса.'
    }
    $details = @($client.data.activities | Where-Object { $_.id -eq $ActivityId })
    if ($details.Count -ne 1 -or $details[0].version -lt 1) {
        throw 'Версия активности в запросе не подтверждена.'
    }
    $probe.stage = 'write_client'
    $unchanged = Invoke-CrmRequest PATCH $clientPath @{version = $version}
    $probe.client_patch = $unchanged.status
    Confirm-ProbeStatus $unchanged 200
    if ($unchanged.data.version -ne $version -or $unchanged.data.id -ne $activity.data.client_id) {
        throw 'Версия или ID запроса в ответе отличаются.'
    }
    $probe.stage = 'write_activity'
    $conflict = Invoke-CrmRequest PATCH $activityPath @{version = 0}
    $probe.activity_patch = $conflict.status
    Confirm-ProbeStatus $conflict 409
    if ($conflict.data.error -ne 'Запись уже изменена. Обновите карточку.') {
        throw 'Ответ 409 не подтвердил проверку версии активности.'
    }
    $recheck = Invoke-CrmRequest GET $clientPath
    Confirm-ProbeStatus $recheck 200
    $after = @($recheck.data.activities | Where-Object { $_.id -eq $ActivityId })
    if ($after.Count -ne 1 -or (@('id','version','kind','body','event_date','meeting_url') |
        Where-Object { $after[0][$_] -cne $details[0][$_] })) {
        throw 'Активность изменилась во время проверки.'
    }
    if ($recheck.data.client.version -ne $version) { throw 'Запрос изменился во время проверки.' }
    $probe.stage = 'verified'
}

function Invoke-TransferCall($Message) {
    $method = $Message.method
    $path = $Message.path
    $body = $Message.body
    if ($method -ceq 'GET' -and $null -eq $body -and
        $path -cmatch '^/api/(permissions/current|dashboard/(meetings|diagnostics|custdev)(\?[^#\s]*)?|(clients|activities|files)/[1-9][0-9]*)$') {
        return Invoke-CrmRequest $method $path
    }
    if ($method -ceq 'PATCH' -and $path -cmatch '^/api/activities/[1-9][0-9]*$' -and
        $body -is [Collections.IDictionary] -and ($body.version -is [int] -or $body.version -is [long]) -and $body.version -gt 0) {
        $allowed = @('version','kind','event_date','meeting_url','body')
        if (-not @($body.Keys | Where-Object { $_ -cnotin $allowed }).Count) {
            return Invoke-CrmRequest $method $path $body
        }
    }
    return @{status = 400; error = 'Запрос не входит в операции переноса.'}
}

function Start-TransferPipe {
    Write-Host 'Сессия CRM открыта. Помощник ждёт команды. Для выхода закройте сеанс командой stop.'
    while ($true) {
        $pipe = [IO.Pipes.NamedPipeServerStream]::new($pipeName, 'InOut', 1, 'Byte', $pipeOption)
        try {
            $pipe.WaitForConnectionAsync().GetAwaiter().GetResult()
            $reader = [IO.StreamReader]::new($pipe, $utf8, $false, 4096, $true)
            $writer = [IO.StreamWriter]::new($pipe, $utf8, 4096, $true)
            $timeout = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(35))
            $writer.AutoFlush = $true
            try {
                $line = $reader.ReadLineAsync($timeout.Token).AsTask().GetAwaiter().GetResult()
                if (-not $line) { continue }
                $message = ConvertFrom-Json -InputObject $line -AsHashtable
                if ($message.stop -eq $true -and $message.Count -eq 1) {
                    $closed = Invoke-CrmRequest POST '/api/logout' @{}
                    $ended = $closed.status -in 200,401
                    if ($ended) { $script:loggedIn = $false }
                    $writer.WriteLine((@{status = $closed.status; closed = $ended} | ConvertTo-Json -Compress))
                    if ($ended) { return }
                    continue
                }
                $result = Invoke-TransferCall $message
                $writer.WriteLine((ConvertTo-Json -InputObject $result -Depth 30 -Compress))
            } catch {
                if ($pipe.IsConnected) {
                    $writer.WriteLine('{"status":502,"error":"Запрос не подтверждён. Перечитайте запись до повторной записи."}')
                }
            } finally { $timeout.Dispose(); $writer.Dispose(); $reader.Dispose() }
        } catch [IO.IOException] {
            # A disconnected caller does not end the CRM session.
        } finally { $pipe.Dispose() }
    }
}

if ($Mode -eq 'Call') {
    $line = [Console]::In.ReadToEnd()
    $message = ConvertFrom-Json -InputObject $line -AsHashtable | ConvertTo-Json -Depth 20 -Compress
    $pipe = [IO.Pipes.NamedPipeClientStream]::new('.', $pipeName, 'InOut', $pipeOption)
    try {
        $pipe.Connect(3000)
        $writer = [IO.StreamWriter]::new($pipe, $utf8, 4096, $true)
        $reader = [IO.StreamReader]::new($pipe, $utf8, $false, 4096, $true)
        $timeout = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(35))
        try {
            $writer.AutoFlush = $true
            $writer.WriteLine($message)
            $responseLine = $reader.ReadLineAsync($timeout.Token).AsTask().GetAwaiter().GetResult()
            if (-not $responseLine) { throw 'Помощник не подтвердил результат.' }
            $responseLine
        } finally { $timeout.Dispose(); $reader.Dispose(); $writer.Dispose() }
    } finally { $pipe.Dispose() }
    exit
}

$probe = [ordered]@{started_at = [DateTimeOffset]::Now.ToString('o'); activity_id = $ActivityId; stage = 'starting'}
$http = $null
$loggedIn = $false
try {
    $http = New-CrmClient
    if ($Mode -eq 'Tls') {
        $response = Invoke-CrmRequest GET '/api/permissions/current'
        Confirm-ProbeStatus $response 401
        'TLS и проверка имени сервера пройдены. Без входа API отвечает HTTP 401.'
        return
    }
    $probe.stage = 'input'
    if ($Mode -eq 'Probe') { $probe | ConvertTo-Json | Set-Content -LiteralPath $resultFile -Encoding utf8 }
    $email = Read-Host 'Почта CRM'
    $secret = Read-Host 'Код входа CRM' -AsSecureString
    try {
        $probe.stage = 'login'
        $response = Invoke-CrmRequest POST '/api/login' @{
            email = $email
            code = [Net.NetworkCredential]::new('', $secret).Password
        }
        $probe.login = $response.status
        Confirm-ProbeStatus $response 200
        $loggedIn = $true
    } finally { $secret.Dispose(); $email = $null; $response = $null }

    if ($Mode -eq 'Probe') {
        Test-CrmAccess
        Write-Host 'Чтение и право записи подтверждены. Значения карточек не менялись.'
    } else {
        Start-TransferPipe
    }
} catch {
    Write-Host "CRM: проверка не завершена на этапе $($probe.stage)."
    if ($Mode -eq 'Tls') { throw }
} finally {
    if ($loggedIn) {
        try { $probe.logout = (Invoke-CrmRequest POST '/api/logout' @{}).status }
        catch { $probe.logout = 'unknown' }
    }
    if ($http) { $http.Dispose() }
    if ($Mode -eq 'Probe') {
        $probe.finished_at = [DateTimeOffset]::Now.ToString('o')
        $probe | ConvertTo-Json | Set-Content -LiteralPath $resultFile -Encoding utf8
        if ($probe.stage -ne 'verified' -or $probe.logout -ne 200) { exit 1 }
    }
}
