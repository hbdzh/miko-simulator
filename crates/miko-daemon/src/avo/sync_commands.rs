use super::*;

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct Start {
    leader: String,
    followers: Vec<String>,
    options: Option<SyncOptions>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct Options {
    options: SyncOptions,
}

impl AvoProvider {
    pub(super) async fn sync_command(&self, method: &str, params: Value) -> MikoResult<Value> {
        let mut session = self.sync.lock().await;
        let devices: BTreeMap<_, _> = self
            .running
            .lock()
            .await
            .iter()
            .map(|(id, vm)| (id.clone(), vm.boot_id))
            .collect();
        let boot = |id: &str| {
            devices
                .get(&name(id)?)
                .copied()
                .ok_or_else(|| MikoError::not_found(format!("Avo device {id} is stopped")))
        };
        let update = match method {
            "sync.status" | "sync.stop" => {
                let _: NoParams = parse_params(params)?;
                (method == "sync.stop").then_some(SyncParams {
                    leader: None,
                    followers: vec![],
                    options: None,
                })
            }
            "sync.start" => {
                let start: Start = parse_params(params)?;
                Some(SyncParams {
                    leader: Some(boot(&start.leader)?),
                    followers: start
                        .followers
                        .iter()
                        .map(|id| boot(id))
                        .collect::<MikoResult<_>>()?,
                    options: start.options,
                })
            }
            _ => {
                let current = session
                    .as_ref()
                    .ok_or_else(|| MikoError::not_found("no active synchronization session"))?;
                let mut leader = current.leader;
                let mut followers = current.followers.clone();
                let mut options = current.options;
                if method == "sync.set_options" {
                    options = parse_params::<Options>(params)?.options;
                } else {
                    let device = boot(&parse_params::<DeviceParams>(params)?.device)?;
                    match method {
                        "sync.set_leader" if device != leader => {
                            if self
                                .by_boot(leader)
                                .await?
                                .session
                                .lock()
                                .await
                                .as_ref()
                                .is_some_and(|s| s.recording.is_some() || s.playback.is_some())
                            {
                                return Err(MikoError::busy(
                                    "stop recording or playback before switching the leader",
                                ));
                            }
                            followers.remove(&device);
                            followers.insert(leader);
                            leader = device;
                        }
                        "sync.set_leader" => {}
                        "sync.add_follower" => {
                            followers.insert(device);
                        }
                        "sync.remove_follower" => {
                            followers.remove(&device);
                        }
                        _ => return Err(MikoError::not_found(method)),
                    }
                }
                Some(SyncParams {
                    leader: (!followers.is_empty()).then_some(leader),
                    followers: followers.into_iter().collect(),
                    options: Some(options),
                })
            }
        };
        if let Some(update) = update {
            self.apply_sync(&mut session, update).await?;
        }
        let Some(current) = session.as_ref() else {
            return Ok(Value::Null);
        };
        let names: BTreeMap<_, _> = devices.iter().map(|(id, boot)| (*boot, id)).collect();
        let followers: Vec<_> = current.followers.iter().filter_map(|boot| names.get(boot))
            .map(|id| json!({"device":id,"status":{"state":"ready"},"counters":{"forwarded":0,"dropped":0}})).collect();
        Ok(
            json!({"id":current.leader,"leader":names.get(&current.leader),"followers":followers,
            "options":current.options,"started_at":current.started_at}),
        )
    }
}
