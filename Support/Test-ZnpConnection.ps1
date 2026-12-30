[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Server,

    [ValidateRange(1, 65535)]
    [int]$Port = 20108,

    [ValidateRange(1, 60)]
    [int]$TimeoutSeconds = 5
)

$ErrorActionPreference = 'Stop'

function Read-ZnpBytes {
    param($Stream, [byte[]]$Buffer, $Timer, [int]$BudgetMs)

    $offset = 0
    while ($offset -lt $Buffer.Length) {
        $remaining = $BudgetMs - $Timer.ElapsedMilliseconds
        if ($remaining -le 0) {
            throw 'Timed out waiting for a complete response.'
        }
        $Stream.ReadTimeout = [int]$remaining
        try {
            $count = $Stream.Read($Buffer, $offset, $Buffer.Length - $offset)
        } catch {
            $cause = $_.Exception.GetBaseException()
            if ($cause -is [System.Net.Sockets.SocketException] -and
                $cause.SocketErrorCode -eq [System.Net.Sockets.SocketError]::TimedOut) {
                throw 'Timed out waiting for a complete response.'
            }
            throw
        }
        if ($count -eq 0) {
            throw 'TCP peer closed before a complete response arrived.'
        }
        $offset += $count
    }
}

function Test-ZnpCommand {
    param($Stream, [string]$Name, [byte]$Command, [int[]]$ResponseLengths, [int]$BudgetMs)

    [byte[]]$request = 0xFE, 0, 0x21, $Command, (0x21 -bxor $Command)
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $Stream.WriteTimeout = $BudgetMs
    $Stream.Write($request, 0, $request.Length)

    $sof = [byte[]]::new(1)
    $header = [byte[]]::new(3)
    while ($true) {
        Read-ZnpBytes $Stream $sof $timer $BudgetMs
        if ($sof[0] -ne 0xFE) {
            continue
        }

        Read-ZnpBytes $Stream $header $timer $BudgetMs
        $length = [int]$header[0]
        if ($length -gt 250) {
            throw "Invalid ZNP payload length $length."
        }

        # The last byte following the header is the frame check sequence.
        $body = [byte[]]::new($length + 1)
        Read-ZnpBytes $Stream $body $timer $BudgetMs
        $fcs = 0
        foreach ($value in $header + $body) {
            $fcs = $fcs -bxor $value
        }
        if ($fcs -ne 0) {
            throw 'Invalid ZNP frame checksum.'
        }

        # Asynchronous indications can arrive before the synchronous reply.
        if (($header[1] -band 0xE0) -eq 0x40) {
            continue
        }
        if ($header[1] -ne 0x61 -or $header[2] -ne $Command) {
            throw ('Unexpected ZNP response command {0:X2} {1:X2}.' -f $header[1], $header[2])
        }
        if ($length -notin $ResponseLengths) {
            throw "Unexpected $Name response payload length $length."
        }

        $frame = [byte[]]($sof + $header + $body)
        Write-Output ('{0} PASS ({1} payload bytes, valid checksum): {2}' -f
            $Name, $length, ([BitConverter]::ToString($frame).Replace('-', ' ')))
        return
    }
}

$budgetMs = $TimeoutSeconds * 1000
$client = [System.Net.Sockets.TcpClient]::new()
$stage = 'TCP connect'
try {
    $connect = $client.ConnectAsync($Server, $Port)
    if (-not $connect.Wait($budgetMs)) {
        throw 'Timed out connecting to the TCP listener.'
    }
    $stream = $client.GetStream()

    $stage = 'SYS_PING'
    Test-ZnpCommand $stream $stage 0x01 @(2) $budgetMs
    $stage = 'SYS_VERSION'
    Test-ZnpCommand $stream $stage 0x02 @(5, 9, 10, 14) $budgetMs
} catch {
    [Console]::Error.WriteLine(('{0} failed: {1}' -f $stage, $_.Exception.GetBaseException().Message))
    exit 1
} finally {
    $client.Dispose()
}
