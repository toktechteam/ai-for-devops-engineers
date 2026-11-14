# SRE Log Reader — Lab Setup

Zero assumptions in this file. Every step says exactly what to click, what
to type, and what you should see. Follow it top to bottom.

## Answering the obvious question first: do you upload the whole zip to CloudShell?

**No.** `RCA_Product_Package.zip` has 8 files, but **only 1 file ever gets
uploaded to CloudShell**: `setup_rca_product_infra.sh`. Here's why, and
what every other file in the zip is actually for:

| File in the zip | What it's for | Upload to CloudShell? |
|---|---|---|
| `setup_rca_product_infra.sh` | The one script that builds everything (Lambda, API Gateway, EC2, S3, IAM — all of it) | **Yes — this is the only one** |
| `cleanup_rca_product_infra.sh` | The script that tears everything down when you're done | **Yes, but only later, in Step 7** |
| `README.md` | Background reading — what the product is, how a request flows end to end | No — just read it on your computer |
| `SETUP.md` | This file | No — just read it on your computer |
| `backend/api_backend_lambda.py` | A **reference copy** of the Lambda code, for reading — the setup script builds the real one itself, from code embedded inside it | No |
| `backend/lambda_authorizer.py` | Same — reference copy only, the script builds the real one | No |
| `ec2-bff/server.py`, `ec2-bff/static/index.html` | Same — reference copies of the UI/proxy code, the script builds these itself on the EC2 instance | No |

In short: unzip it on your computer, open `setup_rca_product_infra.sh` in
a text editor if you're curious what it does, but the **only file you ever
touch in CloudShell is that one script**. Everything else it needs, it
writes itself.

## Setup

### Step 1: Unzip the package on your computer

You already have `RCA_Product_Package.zip` downloaded. Unzip it. You'll
see the 8 files listed in the table above.

### Step 2: Open AWS CloudShell

In the AWS Console, click the CloudShell icon (terminal icon, top
toolbar) — or go to `https://console.aws.amazon.com/cloudshell/home` — in
the **region you want this deployed to**.

By default the script deploys to `us-east-1`. If you want a different
region, you'll edit one line in Step 4 before running it.

### Step 3: Upload `setup_rca_product_infra.sh` — and only this file

In the CloudShell window:
1. Click the **Actions** menu (the `⋮` icon, or "Actions" button, in the
   CloudShell toolbar).
2. Click **Upload file**.
3. In the file picker, navigate to where you unzipped the package, go
   into the folder, and select **`setup_rca_product_infra.sh`** — just
   this one file, nothing else.
4. Confirm the upload.

Check it landed:
```bash
ls -la setup_rca_product_infra.sh
```
You should see it in your CloudShell home directory (`~`).

**Sanity check — confirm you have the correct, current version** (this
matters — an old cached copy on your computer can silently be the wrong
one):
```bash
grep -c "generating the standard sample runbook" setup_rca_product_infra.sh
```
This must print `1`. If it prints `0`, you uploaded an outdated copy —
go back to Step 1, unzip the package again, and re-upload.

### Step 4 (optional): Change the region

Only do this if you don't want `us-east-1`. Open the file in CloudShell's
editor and change the `REGION=us-east-1` line near the top:
```bash
nano setup_rca_product_infra.sh
```
Find `REGION=us-east-1`, change it, save (`Ctrl+O`, Enter, `Ctrl+X` to
exit nano). Skip this step entirely if `us-east-1` is fine.

### Step 5: Run it

```bash
bash setup_rca_product_infra.sh
```

Partway through, it will print something like this and wait for you to
type:
```
Open https://checkip.amazonaws.com in the SAME BROWSER you'll use to open
this app (not in CloudShell) and paste the IP it shows you below.
Your browser's public IP:
```
Open a **new browser tab** (not CloudShell), go to
`https://checkip.amazonaws.com`, copy the IP address it shows you, come
back to the CloudShell terminal, paste that IP, and press Enter.

Then just wait. It prints a status line for each phase it's running
through (network setup, S3, security groups, VPC endpoint, IAM roles, the
two Lambda functions, API Gateway, EC2). Total time: about 5–8 minutes.
The VPC endpoint step is usually the slowest single part (30–90 seconds)
— that's normal, let it finish.

### Step 6: Open the app

At the very end, the script prints something like:
```
Open: http://34.201.x.x:8080
(only reachable from your current IP: <the IP you entered above>)
```

**Wait 60–90 seconds after this line appears** before opening that URL —
the EC2 instance is still installing and starting the app in the
background even though the script itself has finished. If you open it too
soon, the page either won't load or every request will fail — that's not
a bug, just give it the extra minute.

Then open that `http://...:8080` URL in your browser.

### Step 7: Test it

Go to the "Test these logs" section further down in this file. Paste each
log into the app's text box and click "Get RCA" — every result listed
there is already verified against the real deployed code, so you know
exactly what you should see.

## Cleanup

When you're completely done with the lab (after recording, after
students finish, whenever):

1. In the **same CloudShell session and region** you used for setup,
   upload `cleanup_rca_product_infra.sh` the same way as Step 3 above
   (Actions → Upload file → select that one file).
2. Run it:
   ```bash
   bash cleanup_rca_product_infra.sh
   ```

This tears down the EC2 instance, API Gateway, both Lambdas, the VPC
endpoint, security groups, the S3 bucket, and the IAM roles the setup
script created. **Don't skip this** — the VPC endpoint is the one thing
here with an ongoing hourly cost, and it keeps billing until it's deleted.

If it reports anything still stuck (a security group it couldn't delete
immediately), that's expected occasionally — it already retries
automatically for about 2 minutes. If something's still stuck after that,
it tells you exactly which resource and what command to re-run.

## Test these logs

These are the exact sample logs from Chapters 3, 5 and 7 — paste any of
them into the app's text box and click "Get RCA". The setup script
uploads the standard 5-section `runbook.md` (`Pod CrashLoopBackOff`,
`Database Connection Pool Exhausted`, `Disk Space Alert`, `SSL Certificate
Expiry`, `High API Latency`) automatically, so these should work right
after setup finishes with no extra steps. Every result below was verified
directly against the deployed scoring code, not guessed.

### 1. Guardrail block — `leaky-app.log`

Should return **zero tokens used** and a "BLOCKED BY GUARDRAIL" result —
nothing reaches the model. Requires the Chapter 5 guardrail to be wired up.

```
2026-09-29T10:14:02.118Z INFO  [payment-svc] Starting payment-svc v2.4.1 (pid 4121) on host ip-172-31-20-14
2026-09-29T10:14:02.301Z INFO  [payment-svc] Loading configuration from environment
2026-09-29T10:14:02.302Z DEBUG [payment-svc] DATABASE_URL=postgres://payments_app:Pr0d-S3cret-2026@payments-db.internal:5432/payments
2026-09-29T10:14:02.303Z DEBUG [payment-svc] AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE
2026-09-29T10:14:02.304Z DEBUG [payment-svc] AWS_REGION=us-east-1
2026-09-29T10:14:02.410Z INFO  [payment-svc] HikariPool-1 - Starting...
2026-09-29T10:14:07.512Z ERROR [payment-svc] HikariPool-1 - Connection is not available, request timed out after 5000ms
2026-09-29T10:14:07.513Z WARN  [payment-svc] Unable to acquire JDBC connection to payments-db.internal:5432; retrying (1/3)
2026-09-29T10:14:22.901Z FATAL [payment-svc] Could not connect to database after 3 attempts: java.net.SocketTimeoutException: connect timed out
2026-09-29T10:14:22.905Z INFO  [payment-svc] Shutting down (exit code 1)
```

### 2. PII masking, no runbook match — `auth-service.log`

Should pass the guardrail, mask the emails/IPs/phone number locally
(`[EMAIL]`, `[IP]`, `[PHONE]`), then return troubleshooting steps + RCA for
a brute-force login attack — **not grounded**, answered from general
knowledge.

```
2026-09-29T11:02:10.004Z INFO  [auth-svc] Listening on :8443 (TLS enabled)
2026-09-29T11:02:41.337Z WARN  [auth-svc] Failed login for user dev.team@example.com from 203.0.113.50 (reason=bad_password)
2026-09-29T11:02:42.415Z WARN  [auth-svc] Failed login for user billing@example.com from 203.0.113.50 (reason=unknown_user)
2026-09-29T11:02:43.501Z WARN  [auth-svc] Failed login for user ops.lead@example.com from 203.0.113.50 (reason=bad_password)
2026-09-29T11:02:45.310Z INFO  [auth-svc] Successful login for user qa.team@example.com from 10.24.8.17
2026-09-29T11:02:46.402Z ERROR [auth-svc] Account locked: ops.lead@example.com after 5 failed attempts in 5s
2026-09-29T11:03:15.771Z WARN  [auth-svc] 25 failed logins from 203.0.113.50 in 35s across 6 distinct usernames; no rate limit configured for /v1/login
2026-09-29T11:03:16.002Z ERROR [auth-svc] Paging on-call engineer at +1-555-0100: possible credential-stuffing attack
```

### 3. Grounded match — `crashloop.log` → *Pod CrashLoopBackOff*

Verified: **grounded = true**, score 0.350, matched section `Pod
CrashLoopBackOff`.

```
2026-09-20T03:14:02Z kubectl describe pod web-7d9f8c6b7-x2kqp -n default
Name:         web-7d9f8c6b7-x2kqp
Status:       Running
Containers:
  app:
    State:          Waiting
      Reason:       CrashLoopBackOff
    Last State:     Terminated
      Reason:       OOMKilled
      Exit Code:    137
    Restart Count:  14
    Limits:
      memory:  256Mi
Events:
  Warning  BackOff    2m (x38 over 20m)  kubelet  Back-off restarting failed container app in pod web-7d9f8c6b7-x2kqp_default
  Warning  Unhealthy  1m (x9 over 15m)   kubelet  Liveness probe failed: Get "http://10.0.3.14:8080/healthz": dial tcp 10.0.3.14:8080: connect: connection refused
--- container logs (app) ---
2026-09-20T03:13:57Z [warn] cache growing past 200MB, gc not keeping up
2026-09-20T03:13:58Z [fatal] runtime: out of memory: cannot allocate 41943
```

### 4. Grounded match — SSL cert log → *SSL Certificate Expiry*

Verified: **grounded = true**, score 0.693, matched section `SSL
Certificate Expiry`.

```
2026-09-23 02:10:04 [monitoring] TLS certificate check failed for api.example.com
2026-09-23 02:10:04 [monitoring] clients reporting NET::ERR_CERT_DATE_INVALID in browser
2026-09-23 02:10:05 openssl s_client -connect api.example.com:443: notAfter=Sep 22 23:59:59 2026 GMT
2026-09-23 02:10:05 [alert] certificate expiry monitor: cert for api.example.com expired 2h ago, auto-renewal did not run
```

### 5. Grounded match — latency log → *High API Latency*

Verified: **grounded = true**, score 0.480, matched section `High API
Latency`.

```
2026-09-23 10:44:12 [metrics] p99 latency on /v1/checkout: 4200ms (baseline: 180ms)
2026-09-23 10:44:12 [metrics] no corresponding traffic spike -- request rate steady at baseline
2026-09-23 10:44:13 [metrics] downstream dependency payments-db p99 query time: 3900ms (baseline: 40ms)
2026-09-23 10:44:14 [alert] API latency SLO breached on /v1/checkout for 5 consecutive minutes
```

### 6. Not grounded — `nginx-502.log`

Verified: **grounded = false** (score 0.146, below the 0.22 threshold) —
closest section is `Database Connection Pool Exhausted`, but not close
enough to actually be about it. Should still return a full, confident
troubleshooting + RCA answer from general SRE knowledge, not a refusal.

```
2026-09-21 09:02:11 [error] 1842#1842: *5011 connect() failed (111: Connection refused) while connecting to upstream, client: 203.0.113.44, server: api.example.com, request: "GET /v1/orders/8841 HTTP/1.1", upstream: "http://10.0.4.12:8081/v1/orders/8841", host: "api.example.com"
2026-09-21 09:02:11 172.31.6.201 - - [21/Sep/2026:09:02:11 +0000] "GET /v1/orders/8841 HTTP/1.1" 502 559 "-" "PostmanRuntime/7.36.0"
2026-09-21 09:02:19 [error] 1842#1842: *5015 no live upstreams while connecting to upstream, client: 203.0.113.46, server: api.example.com, request: "GET /v1/orders/8842 HTTP/1.1", upstream: "http://backend_pool/v1/orders/8842", host: "api.example.com"
```

### 7. Not grounded — `oom-kill.log`

Verified: **grounded = false** (score 0.186). Still gets a full confident
answer about the kernel OOM-killer, not a refusal.

```
2026-09-22T14:07:40.112201+00:00 ip-10-0-2-88 kernel: [884213.552145] java invoked oom-killer: gfp_mask=0x140dca(GFP_HIGHUSER_MOVABLE|__GFP_COMP), order=0, oom_score_adj=0
2026-09-22T14:07:40.113501+00:00 ip-10-0-2-88 kernel: [884213.553501] Out of memory: Killed process 24801 (java) total-vm:4823124kB, anon-rss:3980112kB, file-rss:2048kB, shmem-rss:0kB, UID:1000 pgtables:8192kB oom_score_adj:0
2026-09-22T14:07:41.002011+00:00 ip-10-0-2-88 systemd[1]: app.service: Main process exited, code=killed, status=9/KILL
2026-09-22T14:07:41.002305+00:00 ip-10-0-2-88 systemd[1]: app.service: Failed with result 'oom-kill'.
```

### 8. Not grounded, unrelated to any section

A plain-English question with nothing to do with any runbook section —
proves the grounding fix no longer false-matches on throwaway words.
Verified: **grounded = false** (score 0.285, but only 1 shared word with
the closest section, below the required minimum of 2).

```
What's the best way to onboard a new engineer to our team this week?
```

## If something goes wrong

| Symptom | What to check |
|---|---|
| Script errors out partway through | Just fix the error and run `bash setup_rca_product_infra.sh` again — every resource it creates checks for an existing one first and reuses or rebuilds it, so re-running is safe and doesn't require cleanup first |
| Page doesn't load after opening the URL | You may have opened it less than 60–90s after the script finished — wait and retry. If it still fails, your browser's public IP may not match what you entered in Step 5 (check at `https://checkip.amazonaws.com` again) |
| "not grounded" on every single log, including the ones above that should ground | Something's off with the S3 upload — check with `source ~/rca-product/resource-ids.env && aws s3 ls s3://$RCA_RUNBOOK_BUCKET/` — you should see `runbook.md` listed |
| An error message appears instead of a result | Copy the exact error text and bring it back here — don't guess at a fix |

For anything deeper — what each part of the architecture does, why it's
built this way — see `README.md`.
