# Model servers

How each model of the current release was served: the systemd unit that ran its server on the benchmark's model host, one per run series, copied from that host on 2026-12-20. A Project Maya or Strata unit holds the server's whole settings file inline (`MAYA_CONFIG` or `STRATA_CONFIG`) and writes it out when the service starts; a llama.cpp unit passes its settings as flags.

| Model on the results page | Unit | Run series | Runs | Unit last changed |
|---|---|---|---|---|
| DeepSeek-V4.1-Flash-1214-Uncensored-GSQ-RCO FAST · AtomicChat IQ2_XXS | [DeepSeek-V4.1-Flash-1214-Uncensored-GSQ-RCO-IQ2_XXS-FAST.service](DeepSeek-V4.1-Flash-1214-Uncensored-GSQ-RCO-IQ2_XXS-FAST.service) | `bcb9ddf6` | 2026-12-16, 2026-12-17 | 2026-12-16 22:06 UTC |
| GLM-5.3-Flash-Maya-M · peasantsmith IQ2_S | [GLM-5.3-Flash-Maya-M-IQ2_S.service](GLM-5.3-Flash-Maya-M-IQ2_S.service) | `f5731bb8` | 2026-12-06 | 2026-12-01 23:42 UTC |
| Inkling-2-Mini-SQv2-20 | [Inkling-2-Mini-SQv2-20.service](Inkling-2-Mini-SQv2-20.service) | `d30e32f4` | 2026-12-05 | 2026-12-01 23:42 UTC |
| Qwen3.8-Flash-Next · Unsloth UD-Q5_K_XL | [Qwen3.8-Flash-Next-UD-Q5_K_XL.service](Qwen3.8-Flash-Next-UD-Q5_K_XL.service) | `054b8332` | 2026-12-04, 2026-12-05 | 2026-12-01 23:42 UTC |
| Qwen3.8-27B · Unsloth UD-Q4_K_XL v3.1 | [Qwen3.8-27B-UD-Q4_K_XL.service](Qwen3.8-27B-UD-Q4_K_XL.service) | `9d24395d` | 2026-11-21, 2026-11-22 | 2026-12-01 23:42 UTC |

Every unit but the Qwen3.8-27B one was last changed before its runs, so it is the setup they ran with. The Qwen3.8-27B unit was rewritten when the host was reinstalled after its runs; its llama-server flags match the command line those runs recorded, and only the model file's folder differs.

**Qwen3.8-Flash-Next · Unsloth UD-IQ2_XS** (run series `0b39900e`, run 2026-11-19) has no unit here: its unit went with the host's reinstall. That run recorded only its server, Strata 0.1.61, and a command line that names a settings file.

Each copy differs from the host's unit only in this:

- The original comments are left out. They held the host's address and the operator's notes.
- The host's folders are placeholders: `<builds>` (server builds), `<nvme-models>` (the model's working copy on fast storage), `<hdd-models>` and `<hdd-mount>` (where the model files are kept), `<api-key-file>`.
- The service's name is `<service>` and its account `<user>`.
- The line that forwarded the server's port over the host's private network is left out.

No unit holds the API key itself: the server reads it from `<api-key-file>` when it starts.

Once the model host's memory collector is updated, runs record this themselves: the collector reads the settings file a server's command line names, and a run's saved logs keep it under `server/` next to the server's command line in `run-summary.json` ([runbook](../../docs/runbook.md#run-series-and-contributions)).
