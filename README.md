# Infrastructure Validation with Pester

This small tool allows various infrastructure targets to be defined in a json file, which are then tested in parallel, with the results shown through Pester.

Supported types of checks are ping, TCP ports, HTTP status, and TLS certificate expiry.

I've used this when making infrastructure or system changes (such as switch or router upgrades) as a fast way to validate the changes and ensure all services and systems are reachable.

## Requirements

- PowerShell 7
- Pester 5.2 or later, only needed for the default view. See https://pester.dev/docs/introduction/installation, or on Windows:

```powershell
Install-Module -Name Pester -Force -SkipPublisherCheck -Scope CurrentUser
```

## Usage

Clone the repository, define your own json file or copy `targets.example.json` to `targets.json`, and execute `Run.ps1`. This will run all tests once. Add `-Loop` to run them every 10 seconds, in which case changes to the json file are picked up while it's running.

| Parameter | Description |
| --- | --- |
| `-TargetsFile` | The json file to use. Defaults to `targets.json` next to the script. |
| `-Tag` | Only run checks with at least one of these tags, e.g. `-Tag Core,Web`. |
| `-Loop` | Keep running until stopped. Without it, the tests run once, see [Exit codes](#exit-codes). |
| `-IntervalSeconds` | Time to wait between runs with `-Loop`. Defaults to 10. |
| `-ChangesOnly` | Only show checks that go down or come back. |
| `-SaveBaseline` | Run once and save the results to a new file. |
| `-Baseline` | Only show differences from a saved baseline. |
| `-LogPath` | Append every result to a `.csv` or `.jsonl` file. |
| `-ThrottleLimit` | How many checks to run at the same time. Defaults to 32. |

### Validating a change

Save a baseline before starting, then watch for differences from it while you work. Anything that was already failing beforehand is left out.

```powershell
.\Run.ps1 -SaveBaseline before.json
.\Run.ps1 -Baseline before.json -Loop -ChangesOnly -LogPath upgrade.csv
```

```
14:01:30  Watching 24 checks, 1 failing.
14:02:10  DOWN  TCP   core-sw (10.0.0.1:22) - timed out after 500 ms
14:03:40  UP    TCP   core-sw (10.0.0.1:22) - connected in 3 ms (failed for 90s)
```

Without `-ChangesOnly`, everything that currently differs from the baseline is listed on every run.

### Exit codes

Without `-Loop`, the exit code is `0` if everything passed, `1` if any check failed, and `2` if the checks couldn't be run, for example because of a mistake in the json file. With `-Baseline`, checks that were already failing in the baseline don't count as failures.

## Targets file

See `targets.example.json` for a working example. All sections are optional.

```json
{
    "TimeoutMs": { "TCP": 1000 },
    "Ping": [
        "10.0.0.1",
        { "Target": "10.0.0.2", "Label": "edge-router", "Tags": ["Core"] }
    ],
    "TCP": [
        { "Target": "10.0.0.1", "Port": [22, 443], "Label": "core-sw", "Tags": ["Core"] },
        { "Target": "10.0.0.50", "Port": 3389, "ShouldBeReachable": false }
    ],
    "HTTP": [
        "https://intranet.example.com",
        { "Url": "https://10.0.0.1", "ExpectedStatus": [200, 401], "SkipCertificateCheck": true }
    ],
    "TLS": [
        { "Target": "intranet.example.com", "Port": 443, "MinDaysValid": 30 }
    ]
}
```

| Property | Applies to | Description |
| --- | --- | --- |
| `Label` | All | Friendly name to show. |
| `Tags` | All | List of tags for use with `-Tag`. |
| `TimeoutMs` | All | Defaults to 1000 for ping, 500 for TCP, and 5000 for HTTP and TLS. Defaults for a whole type can be changed with the top level `TimeoutMs`. |
| `ShouldBeReachable` | Ping, TCP | Set to `false` to check that something is blocked. A name that can't be resolved still counts as a failure. |
| `ExpectedStatus` | HTTP | One or more status codes. Defaults to any 2xx. Redirects are followed unless a 3xx code is expected. |
| `SkipCertificateCheck` | HTTP | Set to `true` to allow self-signed certificates. |
| `MinDaysValid` | TLS | Fail when the certificate has fewer days left than this. Defaults to 14. Only the dates are checked, not whether the certificate is trusted. |

## Example

```powershell
PS C:\Code\InfrastructureValidation> .\Run.ps1 -TargetsFile targets.example.json

Running tests from 'C:\Code\InfrastructureValidation\Connectivity.Tests.ps1'
Describing Ping
  [+] 1.1.1.1 - replied in 13 ms 4ms (2ms|3ms)
  [+] 8.8.8.8 - replied in 29 ms 4ms (2ms|2ms)
  [+] Google (google.com) - replied in 94 ms 3ms (2ms|2ms)

Describing TCP
  [+] Blog (xkln.net:80) - connected in 196 ms 5ms (2ms|3ms)
  [+] Blog (xkln.net:443) - connected in 197 ms 3ms (2ms|1ms)
  [+] google.com:81 - timed out after 500 ms, as expected 3ms (1ms|1ms)

Describing HTTP
  [+] https://xkln.net - HTTP 200 in 1006 ms 94ms (62ms|31ms)
  [+] http://google.com - HTTP 301 in 227 ms 3ms (2ms|1ms)

Describing TLS
  [+] xkln.net:443 - certificate expires 2027-03-11 (71 days left, minimum 14) 4ms (2ms|3ms)
Tests completed in 797ms
Tests Passed: 9, Failed: 0, Skipped: 0 NotRun: 0
```

The last times on each line are Pester's own. The checks have already finished by the time Pester reports on them.
