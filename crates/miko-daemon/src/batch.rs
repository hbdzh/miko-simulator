//! Latest device batch for this daemon lifetime. Individual operations reuse the
//! same providers and installation lock as single-device requests.
use crate::{
    avo::{self, AvoProvider},
    jobs::{JobManager, run_job},
    locks::DeviceLocks,
};
use miko_core::{
    Cancel, MikoError, MikoResult,
    provider::{CallCtx, CommandProvider, CommandSpec, NoParams, parse_params},
};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    sync::{Arc, Mutex, MutexGuard},
    time::Duration,
};
use tokio::{task::JoinSet, time::Instant};
use uuid::Uuid;

#[derive(Clone, Copy, Deserialize, Serialize, JsonSchema, PartialEq)]
#[serde(rename_all = "snake_case")]
enum Operation {
    Start,
    Stop,
    Install,
    Clone,
    Delete,
}

#[derive(Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Submit {
    devices: Vec<String>,
    operation: Operation,
    #[serde(default)]
    interval_s: u8,
    apk: Option<String>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Retry {
    id: Uuid,
    device: String,
}

#[derive(Serialize)]
struct Row {
    device: String,
    state: &'static str,
    message: String,
    fraction: Option<f32>,
}

#[derive(Serialize)]
struct Batch {
    id: Uuid,
    operation: Operation,
    running: bool,
    rows: Vec<Row>,
    #[serde(skip)]
    request: Submit,
    #[serde(skip)]
    cancel: Cancel,
}

#[derive(Clone)]
pub(crate) struct BatchProvider {
    avo: Arc<AvoProvider>,
    installer: Option<Arc<dyn CommandProvider>>,
    locks: DeviceLocks,
    jobs: Arc<JobManager>,
    latest: Arc<Mutex<Option<Batch>>>,
}

impl BatchProvider {
    pub(crate) fn new(
        avo: Arc<AvoProvider>,
        installer: Option<Arc<dyn CommandProvider>>,
        locks: DeviceLocks,
        jobs: Arc<JobManager>,
    ) -> Self {
        Self {
            avo,
            installer,
            locks,
            jobs,
            latest: Default::default(),
        }
    }

    fn latest(&self) -> MutexGuard<'_, Option<Batch>> {
        self.latest.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn record(&self, index: usize, state: &'static str, message: &str, fraction: Option<f32>) {
        if let Some(row) = self
            .latest()
            .as_mut()
            .and_then(|batch| batch.rows.get_mut(index))
        {
            row.state = state;
            row.message = message.to_owned();
            row.fraction = fraction;
        }
    }

    async fn execute(&self, ctx: &CallCtx, request: &Submit, device: &str) -> MikoResult<Value> {
        let mut params = json!({"device":device});
        ctx.cancel.check()?;
        let method = match request.operation {
            Operation::Start | Operation::Stop => {
                let running = self.avo.batch_running(ctx, device).await?;
                if request.operation == Operation::Start {
                    if running {
                        params["hold_active"] = json!(true);
                        "avo.status"
                    } else {
                        "device.start"
                    }
                } else if running {
                    "device.stop"
                } else {
                    return Ok(Value::Null);
                }
            }
            Operation::Delete => "device.delete",
            Operation::Clone => {
                params = avo::batch_clone_params(ctx, device)?;
                "device.clone"
            }
            Operation::Install => {
                let provider = self
                    .installer
                    .as_ref()
                    .ok_or_else(|| MikoError::not_found("file.install"))?;
                let (boot, _) = self.avo.running_target(device).await?;
                let _guard = self.locks.try_lock(boot, device, "file.install", None)?;
                params["apk"] = json!(request.apk);
                return provider.call(ctx, "file.install", params).await;
            }
        };
        self.avo.call(ctx, method, params).await
    }

    async fn run(&self, ctx: CallCtx, request: Submit, indices: Vec<usize>) -> MikoResult<Value> {
        let mut active = JoinSet::new();
        let limit = if request.operation == Operation::Clone {
            1
        } else {
            2
        };
        let mut next = Instant::now();
        let request = Arc::new(request);
        for &index in &indices {
            if active.len() == limit {
                active
                    .join_next()
                    .await
                    .transpose()
                    .map_err(|e| MikoError::unexpected(e.to_string()))?;
            }
            while !ctx.cancel.is_cancelled() && Instant::now() < next {
                tokio::time::sleep_until(next.min(Instant::now() + Duration::from_millis(100)))
                    .await;
            }
            if ctx.cancel.is_cancelled() {
                self.record(index, "cancelled", "", None);
                continue;
            }
            next = Instant::now() + Duration::from_secs(u64::from(request.interval_s));
            let worker = self.clone();
            let request = request.clone();
            let mut child = ctx.clone();
            self.record(index, "running", "", None);
            let progress = self.clone();
            child.progress = Arc::new(move |fraction, message| {
                progress.record(index, "running", message, fraction)
            });
            active.spawn(async move {
                match worker
                    .execute(&child, &request, &request.devices[index])
                    .await
                {
                    Ok(_) => worker.record(index, "succeeded", "", Some(1.0)),
                    Err(e) if miko_core::cancel::is_cancelled(&e) => {
                        worker.record(index, "cancelled", "", None)
                    }
                    Err(e) => worker.record(index, "failed", &e.message, None),
                }
            });
        }
        while let Some(result) = active.join_next().await {
            result.map_err(|e| MikoError::unexpected(e.to_string()))?;
        }
        ctx.cancel.check()?;
        if self
            .latest()
            .as_ref()
            .is_some_and(|b| indices.iter().any(|&index| b.rows[index].state == "failed"))
        {
            return Err(MikoError::unexpected("one or more devices failed"));
        }
        Ok(Value::Null)
    }
}

#[async_trait::async_trait]
impl CommandProvider for BatchProvider {
    fn name(&self) -> &str {
        "batch"
    }
    fn commands(&self) -> Vec<CommandSpec> {
        vec![
            CommandSpec::new::<Submit>("batch.submit", "Queue a batch of device operations")
                .destructive(),
            CommandSpec::new::<Retry>(
                "batch.retry",
                "Retry one failed or cancelled device in the latest batch",
            )
            .destructive(),
            CommandSpec::new::<NoParams>(
                "batch.status",
                "Read the latest device batch and per-device progress",
            ),
        ]
    }
    async fn call(&self, ctx: &CallCtx, method: &str, params: Value) -> MikoResult<Value> {
        let mut latest = self.latest();
        if method == "batch.status" {
            let _: NoParams = parse_params(params)?;
            return Ok(latest.as_ref().map_or(Value::Null, |batch| {
                let mut value = json!(batch);
                value["cancelling"] = json!(batch.running && batch.cancel.is_cancelled());
                value
            }));
        }
        if latest.as_ref().is_some_and(|b| b.running) {
            return Err(MikoError::busy("a device batch is running"));
        }
        let (request, indices) = match method {
            "batch.submit" => {
                let mut request: Submit = parse_params(params)?;
                if request.devices.is_empty()
                    || request.interval_s > 30
                    || (request.interval_s != 0 && request.operation != Operation::Start)
                    || ((request.operation == Operation::Install)
                        != request.apk.as_ref().is_some_and(|p| !p.is_empty()))
                {
                    return Err(MikoError::usage(
                        "invalid batch devices, start interval or APK path",
                    ));
                }
                let mut seen = BTreeSet::new();
                for id in &mut request.devices {
                    *id = avo::name(id)?;
                }
                request.devices.retain(|id| seen.insert(id.clone()));
                let indices = (0..request.devices.len()).collect();
                (request, indices)
            }
            "batch.retry" => {
                let retry: Retry = parse_params(params)?;
                let batch = latest
                    .as_ref()
                    .filter(|b| b.id == retry.id)
                    .ok_or_else(|| MikoError::not_found("batch no longer current"))?;
                let row = batch
                    .rows
                    .iter()
                    .position(|r| {
                        r.device == retry.device && matches!(r.state, "failed" | "cancelled")
                    })
                    .ok_or_else(|| MikoError::usage("device cannot be retried"))?;
                (batch.request.clone(), vec![row])
            }
            _ => return Err(MikoError::not_found(method)),
        };
        let (id, cancel) = self.jobs.create(method, None);
        let rows = if method == "batch.retry" {
            latest.take().map(|b| b.rows).unwrap_or_default()
        } else {
            request
                .devices
                .iter()
                .map(|device| Row {
                    device: device.clone(),
                    state: "queued",
                    message: String::new(),
                    fraction: None,
                })
                .collect()
        };
        let mut batch = Batch {
            id,
            operation: request.operation,
            running: true,
            rows,
            request: request.clone(),
            cancel: cancel.clone(),
        };
        for &index in &indices {
            batch.rows[index].state = "queued";
            batch.rows[index].message.clear();
            batch.rows[index].fraction = None;
        }
        let response = json!(batch);
        *latest = Some(batch);
        let worker = self.clone();
        let mut ctx = ctx.clone();
        ctx.cancel = cancel;
        ctx.connection = None;
        ctx.daemon
            .emit("job.started", json!({"job":id,"kind":method,"device":null}));
        tokio::spawn(async move {
            let daemon = ctx.daemon.clone();
            let result = worker.run(ctx, request, indices).await;
            if let Some(b) = worker.latest().as_mut() {
                b.running = false;
            }
            run_job(worker.jobs, daemon, id, async { result }).await;
        });
        Ok(response)
    }
}
