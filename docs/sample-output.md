# Sample output

Illustrative job output from a `Reboot` run in a lab. Device names are made up.

```json
{"type":"device","device":"LAB-IPAD-01","os":"iPadOS","status":"Skipped","reason":"NotSupervised"}
{"type":"device","device":"LAB-WIN-04","os":"Windows","status":"Skipped","reason":"StaleSync"}
{"type":"device","device":"LAB-WIN-01","os":"Windows","status":"Sent","error":null}
{"type":"device","device":"LAB-WIN-02","os":"Windows","status":"Sent","error":null}
{"type":"device","device":"LAB-WIN-03","os":"Windows","status":"Sent","error":null}
{"type":"summary","mode":"Reboot","outcome":"Succeeded","targets":3,"skipped":2,"sent":3,"failed":0}
```

The same run in `Report` mode shows `"status":"WouldReboot"` for each target and `"sent":0` in the summary.
