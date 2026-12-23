// Original copyright notices of the code this file ports or follows, from the
// Second Life viewer and Firestorm sources (indra/):
//   newview/llimprocessing.cpp, newview/llviewermessage.cpp
//     Copyright (C) 2010-2018, Linden Research, Inc.
//     originally LGPL 2.1 only
// Firestorm's changes to these sources: Copyright (C) The Phoenix Firestorm
// Project, Inc. Translated to Rust and modified by the Aurora Viewer
// contributors from October 2026 on (dates in the Git history). LGPL 2.1 code
// is distributed here under GPL-3.0-or-later.
// See NOTICE.md.

//! Opt-in filing of new inventory offers. Direct offers identify the delivered
//! item/category (inventory_offer_handler, llimprocessing.cpp); scripted offers
//! choose their destination in the acceptance bucket (inventory_task_offer_callback,
//! llviewermessage.cpp). Existing inventory is never classified by ownership.
//! The folder is named after the sender, or the region the agent was in when
//! the offer arrived, optionally followed by that day's date (an Aurora
//! feature: Firestorm has no such filing).

use super::World;
use super::inventory::{FetchState, Inventory, actions};
use super::notifications::{im, offered_object};
use aurora_net::build::{BuildCmd, ObjectProps};
use aurora_net::inventory::operations::{Mutation, Operation};
use aurora_net::{InstantMessage, NetCommand, NetEvent};
use glam::Vec3;
use std::collections::{HashMap, HashSet, VecDeque};
use std::time::{Duration, Instant};
use uuid::Uuid;

pub const FOLDER: &str = "Received items";
const LIMIT: usize = 256;
const TIMEOUT: Duration = Duration::from_secs(120);
/// How long an object offer waits for the properties of the objects it may
/// come from, before it is matched with the ones that came.
const OBJECT_WAIT: Duration = Duration::from_secs(3);
/// Between two requests for a rezzed object whose reply had no folder yet.
const FOLDER_RETRY: Duration = Duration::from_secs(1);
/// An offer flagged offline is a stored one, read at login, only when it
/// carries the time it was stored and that time is this old. The grid also
/// flags offline what a vendor's scripted object gives while the agent is
/// online, with no time (seen on the grid, 2026-12-06): it arrives where the
/// agent is.
const STORED_AGE: i64 = 600;

/// The offer was stored while the agent was away and is read at login: it
/// has no region of its own.
fn stored(im: &InstantMessage, now: i64) -> bool {
    im.offline && im.timestamp != 0 && now - i64::from(im.timestamp) > STORED_AGE
}

/// Exact receipt information protects new offers during the first unread baseline.
pub(crate) enum Receipt {
    Item(Uuid),
    Scripted { parent: Uuid, previous: HashSet<Uuid> },
}

/// Find a real ordinary child, never an inventory link or a Library folder.
fn child(inv: &Inventory, parent: Uuid, name: &str) -> Option<Uuid> {
    inv.folders
        .get(&parent)
        .into_iter()
        .flat_map(|folder| folder.children.iter())
        .filter_map(|id| inv.folders.get(id))
        .filter(|f| !f.library && f.info.parent == parent && f.info.type_default == -1 && f.info.name == name)
        .map(|f| f.info.id)
        .min()
}

pub fn root(inv: &Inventory) -> Option<Uuid> {
    child(inv, child(inv, inv.root, super::bridge::FOLDER)?, FOLDER)
}

/// The independent server trees presented together by the Received tab.
pub fn roots(inv: &Inventory) -> Vec<Uuid> {
    actions::system(inv, 50).into_iter().chain(root(inv)).collect()
}

fn children(inv: &Inventory, id: Uuid) -> impl Iterator<Item = Uuid> + '_ {
    inv.folders
        .get(&id)
        .into_iter()
        .flat_map(|folder| folder.children.iter().chain(&folder.items).copied())
}

/// What Direct Delivery put in the Marketplace inbox (FT_INBOX): it arrives
/// with no offer, so nothing else tells the user about it (#752).
pub fn marketplace_deliveries(inv: &Inventory) -> impl Iterator<Item = Uuid> + '_ {
    actions::system(inv, 50).into_iter().flat_map(|id| children(inv, id))
}

/// Count delivered items/categories, not their sender containers or a gift's contents.
pub fn deliveries(inv: &Inventory) -> impl Iterator<Item = Uuid> + '_ {
    let marketplace = marketplace_deliveries(inv);
    let senders = root(inv)
        .and_then(|id| inv.folders.get(&id))
        .into_iter()
        .flat_map(|folder| folder.children.iter().copied())
        .flat_map(|id| children(inv, id));
    marketplace.chain(senders)
}

/// Where an object sent an offer: its region and its position in the region
/// (InstantMessagePlace), the two the offer carries.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Place {
    pub region: Uuid,
    pub position: Vec3,
}

/// One of the agent's objects, from its ObjectProperties: its name, and the
/// folder it was rezzed from, which is where an offer from it is filed.
#[derive(Clone)]
struct OwnObject {
    name: String,
    owner: Uuid,
    folder: Uuid,
}

/// The folder an object offer is filed in.
enum Placed {
    /// The object's folder, the offer's accept destination (Catznip's "Accept in").
    Use(Uuid),
    /// Its properties are still on their way: try again.
    Wait,
    /// Not one of the agent's objects, or not one that can be told apart: the
    /// usual folder of the sender or the region.
    Normal,
}

/// The folder of the agent's own object that has the offer's object name, if
/// it is the only one. `objects` is the (name, folder, own) of each candidate;
/// zero or several matches are an error with their number.
fn offer_folder(object_name: &str, objects: &[(String, Uuid, bool)]) -> Result<Uuid, usize> {
    let folders: Vec<Uuid> = objects
        .iter()
        .filter(|(name, _, own)| *own && name == object_name)
        .map(|(_, folder, _)| *folder)
        .collect();
    match folders.as_slice() {
        [folder] => Ok(*folder),
        other => Err(other.len()),
    }
}

#[derive(Clone)]
struct Sender {
    id: Uuid,
    group: bool,
    /// Only direct avatar offers carry a legacy avatar name in their header.
    legacy: String,
    /// For an object's offer: the place it was sent from, and the object's name
    /// (the offer's FromAgentName).
    place: Option<Place>,
    object_name: String,
    /// The agent's region when the offer arrived; empty for a stored offer,
    /// which arrives at login wherever the agent logs in (`stored`).
    region: String,
    /// When the offer arrived (Unix time): the message's time for a stored
    /// offer, so a backlog read the next morning keeps its own day.
    received: i64,
}

/// How the folder of a delivery is named (Preferences › Inventory ›
/// Received items).
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub struct Naming {
    pub by_region: bool,
    pub date: bool,
}

/// The folder name for a sender or region `base`, followed by the local day
/// of `received` when `date` is on: "Example Region - 2026-12-06".
fn folder_name(base: &str, received: i64, date: bool) -> String {
    use chrono::TimeZone;
    match chrono::Local.timestamp_opt(received, 0).earliest().filter(|_| date) {
        Some(day) => format!("{base} - {}", day.format("%Y-%m-%d")),
        None => base.to_owned(),
    }
}

enum Delivery {
    Item {
        id: Uuid,
        folder: bool,
        answer: Option<Box<NetCommand>>,
    },
    Accept(Box<NetCommand>),
}

struct Pending {
    offer: u64,
    sender: Sender,
    delivery: Delivery,
    since: Instant,
}

struct Moving {
    offer: u64,
    id: Uuid,
    asset_type: i8,
    declined: bool,
}

#[derive(Default)]
pub struct ReceivedItems {
    pub enabled: bool,
    pub enabled_since: i64,
    pub naming: Naming,
    /// `AURORA_DEMO_INVENTORY=received-filing-region…`: the naming for the
    /// run, in place of the settings, which the demo never changes.
    pub demo_naming: Option<Naming>,
    offers: HashMap<u64, Sender>,
    destinations: HashMap<u64, Uuid>,
    asked_groups: HashSet<Uuid>,
    pending: VecDeque<Pending>,
    seen: HashSet<Uuid>,
    /// Retained across a timeout too: a late move must still honor rejection.
    moves: HashMap<Uuid, Moving>,
    mutation: Option<(Uuid, Instant, Option<u64>)>,
    /// Scripted acceptance precedes inventory delivery. Never retire its empty
    /// destination while the simulator is still populating it.
    awaiting: HashMap<Uuid, Instant>,
    cleanup_at: Option<Instant>,
    pub(crate) receipts: Vec<Receipt>,
    /// Preferences › Inventory › Sort opened in same folder: an offer from one
    /// of the agent's own objects is filed in that object's folder.
    pub same_folder: bool,
    /// The place sent with the object offer that comes next (InstantMessagePlace).
    place: Option<Place>,
    /// The properties of the objects asked about, by object id (ObjectProperties).
    objects: HashMap<Uuid, OwnObject>,
    /// Objects whose properties were asked for, once each.
    asked_objects: HashMap<Uuid, Instant>,
}

impl ReceivedItems {
    /// `region`: the agent's region now, the one the offer arrives in.
    pub fn offer(&mut self, im: &InstantMessage, notification: u64, region: &str) {
        // the place belongs to the message that came right after it
        let place = self.place.take();
        if im.dialog == im::TASK_INVENTORY_OFFERED && place.is_none() {
            log::info!("received item filing: object offer without its place: usual place");
        }
        if !self.enabled || im.from_agent_id.is_nil() || (im.offline && im.timestamp != 0 && i64::from(im.timestamp) < self.enabled_since) {
            return;
        }
        let now = crate::ui::inventory::view::now();
        let stored = stored(im, now);
        // no names nor ids: what decided the folder
        log::info!(
            "received item filing: offer (dialog {}, offline {}, sent {} s ago, stored {stored}, region known {})",
            im.dialog,
            im.offline,
            if im.timestamp == 0 { -1 } else { now - i64::from(im.timestamp) },
            !region.trim().is_empty()
        );
        let sender = Sender {
            id: im.from_agent_id,
            group: im.from_group,
            legacy: if im.dialog == im::INVENTORY_OFFERED {
                im.from_name.clone()
            } else {
                String::new()
            },
            place: place.filter(|_| im.dialog == im::TASK_INVENTORY_OFFERED),
            object_name: if im.dialog == im::TASK_INVENTORY_OFFERED {
                im.from_name.clone()
            } else {
                String::new()
            },
            region: if stored { String::new() } else { region.to_owned() },
            received: if stored { i64::from(im.timestamp) } else { now },
        };
        if im.dialog == im::TASK_INVENTORY_OFFERED {
            if self.offers.len() < LIMIT {
                self.offers.insert(notification, sender);
            }
        } else if let Some((kind, id)) = offered_object(&im.binary_bucket)
            && self.pending.len() < LIMIT
            && !self.seen.contains(&id)
        {
            if self.seen.len() >= 4096 {
                self.seen.clear();
            }
            self.seen.insert(id);
            self.pending.push_back(Pending {
                offer: notification,
                sender,
                delivery: Delivery::Item {
                    id,
                    folder: kind == super::notifications::AT_CATEGORY,
                    answer: None,
                },
                since: Instant::now(),
            });
        }
    }

    /// The place of the object offer that comes next (InstantMessagePlace).
    pub(crate) fn note_place(&mut self, region: Uuid, position: Vec3) {
        self.place = Some(Place { region, position });
    }

    /// The properties the simulator sent, for the objects an offer may come from.
    pub(crate) fn note_properties(&mut self, props: &[ObjectProps]) {
        for p in props.iter().filter(|p| !p.name.is_empty()) {
            // a reply with no folder is sent right after a rez: the request
            // is kept, so that placed_folder asks again
            if p.folder_id.is_nil() {
                log::info!(
                    "received item filing: properties of {} came with no folder, asking again",
                    p.object_id
                );
            } else if let Some(asked) = self.asked_objects.remove(&p.object_id) {
                log::info!(
                    "received item filing: properties of {} came after {} ms",
                    p.object_id,
                    asked.elapsed().as_millis()
                );
            }
            if self.objects.len() >= LIMIT * 16 {
                self.objects.clear();
            }
            self.objects.insert(
                p.object_id,
                OwnObject {
                    name: p.name.clone(),
                    owner: p.owner_id,
                    folder: p.folder_id,
                },
            );
        }
    }

    /// The folder of an object offer from one of the agent's own objects, as
    /// Catznip's getFolderFromObject (indra/newview/llpanelinventoryoffer.cpp):
    /// the object at the place the offer was sent from, with the offer's name.
    /// A worn object is matched by its inventory item, whose name and folder are
    /// its object's own and where it is now; no property request is needed. A
    /// rezzed object is matched by its properties: its name, and the folder the
    /// simulator reports for it, which can be older than where its item is now.
    fn placed_folder(&mut self, world: &World, sender: &Sender, place: Place, late: bool, out: &mut Vec<NetCommand>) -> Placed {
        let agent = world.agent_id;
        let Some(main) = world.main_region else {
            log::info!("received item filing: object offer kept: no region yet");
            return Placed::Normal;
        };
        let region = world.regions.get(&main).and_then(|r| r.info.as_ref()).map(|info| info.region_id);
        if sender.id != agent {
            log::info!("received item filing: object offer kept: sent by someone else");
            return Placed::Normal;
        }
        if region != Some(place.region) {
            log::info!("received item filing: object offer kept: sent from another region");
            return Placed::Normal;
        }
        // (object id, region, the worn inventory item or none)
        let mut candidates = Vec::new();
        for (_, o) in world.objects.iter() {
            if o.key.region == main && o.parent_id == 0 && o.position.distance(place.position) < 0.05 {
                candidates.push((o.full_id, o.key.region, o.key.local_id, None));
            }
        }
        if let Some(me) = world.objects.index_of_uuid(&agent).and_then(|i| world.objects.get(i)) {
            for &i in world.objects.children_of(&me.key) {
                if let Some(o) = world.objects.get(i)
                    && let Some(item) = o.attachment_item_id()
                {
                    candidates.push((o.full_id, o.key.region, o.key.local_id, Some(item)));
                }
            }
        }
        // a rezzed object's properties are asked for, once, and waited for
        let now = Instant::now();
        let mut waiting = false;
        for &(object, handle, local, _) in candidates.iter().filter(|c| c.3.is_none()) {
            let known = self.objects.get(&object).is_some_and(|p| !p.folder.is_nil());
            if !known {
                let due = self
                    .asked_objects
                    .get(&object)
                    .is_none_or(|asked| now.duration_since(*asked) >= FOLDER_RETRY);
                if due {
                    self.asked_objects.insert(object, now);
                    // ObjectSelect is what the contents copy does: the simulator answers with the full
                    // properties, the folder included; the Family request does not carry it
                    out.push(NetCommand::Build(BuildCmd::Select {
                        handle,
                        local_ids: vec![local],
                    }));
                    out.push(NetCommand::Build(BuildCmd::Deselect {
                        handle,
                        local_ids: vec![local],
                    }));
                }
                waiting = true;
            }
        }
        if waiting && !late {
            return Placed::Wait;
        }
        // what each candidate is called and where it is, from its inventory item
        // (worn) or its properties (rezzed)
        let identity = |object: &Uuid, item: &Option<Uuid>| -> Option<(String, Uuid, bool)> {
            match item {
                Some(item) => world.inventory.items.get(item).map(|i| (i.name.clone(), i.parent, true)),
                None => self.objects.get(object).map(|p| (p.name.clone(), p.folder, p.owner == agent)),
            }
        };
        for (object, _, _, item) in &candidates {
            let state = match (item, identity(object, item)) {
                (Some(_), Some(_)) => "inventory item in".to_owned(),
                (Some(_), None) => "inventory item not loaded".to_owned(),
                (None, Some(_)) => "properties in".to_owned(),
                (None, None) => match self.asked_objects.get(object) {
                    Some(asked) => format!("properties missing, asked {} ms ago", now.duration_since(*asked).as_millis()),
                    None => "properties missing".to_owned(),
                },
            };
            let name = identity(object, item).map_or_else(|| "-".to_owned(), |(name, _, _)| name);
            log::info!(
                "received item filing: candidate {object} ({}), name {name:?}, {state}",
                if item.is_some() { "worn" } else { "rezzed" }
            );
        }
        let objects: Vec<(String, Uuid, bool)> = candidates
            .iter()
            .filter_map(|(object, _, _, item)| identity(object, item))
            .collect();
        let folder = match offer_folder(&sender.object_name, &objects) {
            Ok(folder) => folder,
            Err(count) => {
                log::info!("received item filing: object offer matches {count} of the agent's objects, usual place");
                return Placed::Normal;
            }
        };
        if actions::destination(&world.inventory, folder) {
            log::info!("received item filing: object offer goes in the folder of the agent's object");
            Placed::Use(folder)
        } else {
            log::info!("received item filing: object offer's folder {folder} cannot take items, usual place");
            Placed::Normal
        }
    }

    /// `id` is still on its way to its sender's folder (filing or moving).
    pub(crate) fn filing(&self, id: Uuid) -> bool {
        self.pending
            .iter()
            .any(|p| matches!(p.delivery, Delivery::Item { id: item, .. } if item == id))
            || self.moves.values().any(|m| m.id == id)
    }

    /// Keep ordinary offer semantics: a declined item can never be filed back
    /// out of the Trash. Accepted scripted deliveries wait for their destination.
    pub fn answer(&mut self, offer: u64, commands: &mut Vec<NetCommand>) {
        let sender = self.offers.remove(&offer);
        if commands.iter().any(|c| {
            matches!(
                c,
                NetCommand::SendImDialog {
                    dialog: im::INVENTORY_DECLINED,
                    ..
                }
            )
        }) {
            self.pending.retain(|p| p.offer != offer);
            for movement in self.moves.values_mut().filter(|m| m.offer == offer) {
                movement.declined = true;
            }
        }
        if !self.enabled || self.pending.len() >= LIMIT {
            return;
        }
        if let Some(index) = commands.iter().position(|c| {
            matches!(
                c,
                NetCommand::SendImDialog {
                    dialog: im::INVENTORY_ACCEPTED,
                    ..
                }
            )
        }) {
            if let Some(destination) = self.destinations.remove(&offer) {
                if let NetCommand::SendImDialog { bucket, .. } = &mut commands[index] {
                    *bucket = destination.as_bytes().to_vec();
                }
            } else if let Some(pending) = self.pending.iter_mut().find(|p| p.offer == offer)
                && let Delivery::Item { answer, .. } = &mut pending.delivery
            {
                *answer = Some(Box::new(commands.remove(index)));
            }
        }
        if let Some(sender) = sender
            && let Some(index) = commands.iter().position(|c| {
                matches!(
                    c,
                    NetCommand::SendImDialog {
                        dialog: im::TASK_INVENTORY_ACCEPTED,
                        ..
                    }
                )
            })
        {
            self.pending.push_back(Pending {
                offer,
                sender,
                delivery: Delivery::Accept(Box::new(commands.remove(index))),
                since: Instant::now(),
            });
        }
    }

    fn fallback(&mut self, out: &mut Vec<NetCommand>) {
        if let Some(pending) = self.pending.pop_front() {
            match pending.delivery {
                Delivery::Accept(command) | Delivery::Item { answer: Some(command), .. } => {
                    // A folder/name failure must never swallow the user's acceptance.
                    out.push(*command);
                }
                Delivery::Item { answer: None, .. } => {}
            }
        }
    }

    fn create(&mut self, parent: Uuid, name: &str, now: Instant, out: &mut Vec<NetCommand>) {
        let request = Uuid::new_v4();
        self.mutation = Some((request, now, self.pending.front().map(|p| p.offer)));
        out.push(NetCommand::EditInventory {
            request,
            change: Mutation {
                operations: vec![Operation::Folder {
                    id: Uuid::new_v4(),
                    parent,
                    name: name.into(),
                    type_default: -1,
                }],
                refresh: vec![parent],
                defer_folder_contents: true,
                ..Default::default()
            },
        });
    }

    fn cleanup(&mut self, inv: &mut Inventory, now: Instant, out: &mut Vec<NetCommand>) {
        if !self.offers.is_empty()
            || !self.moves.is_empty()
            || self.cleanup_at.is_some_and(|at| now.duration_since(at) < Duration::from_secs(2))
        {
            return;
        }
        self.cleanup_at = Some(now);
        self.awaiting.retain(|id, since| {
            now.duration_since(*since) < TIMEOUT && inv.folders.get(id).is_some_and(|f| f.items.is_empty() && f.children.is_empty())
        });
        let Some(root) = root(inv) else { return };
        let Some(trash) = actions::system(inv, 14) else { return };
        inv.request(root);
        let Some(folder) = inv.folders.get(&root).filter(|f| f.state == FetchState::Fetched) else {
            return;
        };
        let senders = folder.children.clone();
        let mut operations = Vec::new();
        let mut requested = 0;
        for id in senders {
            let Some(sender) = inv.folders.get(&id) else { continue };
            if sender.library || sender.info.parent != root || sender.info.type_default != -1 || self.awaiting.contains_key(&id) {
                continue;
            }
            if sender.state != FetchState::Fetched {
                if requested < 32 {
                    inv.request(id);
                    requested += 1;
                }
            } else if sender.items.is_empty() && sender.children.is_empty() {
                // "Delete" in the inventory moves to Trash. Keep that recovery
                // path if a simulator delivery races this empty-folder check.
                operations.push(Operation::Patch {
                    id,
                    folder: true,
                    body: aurora_llsd::llsd_map! { "parent_id" => trash },
                });
                if operations.len() == 32 {
                    break;
                }
            }
        }
        if !operations.is_empty() {
            let request = Uuid::new_v4();
            self.mutation = Some((request, now, None));
            out.push(NetCommand::EditInventory {
                request,
                change: Mutation {
                    operations,
                    refresh: vec![root, trash],
                    ..Default::default()
                },
            });
        }
    }

    fn update(&mut self, world: &mut World, now: Instant) -> Vec<NetCommand> {
        let mut out = Vec::new();
        // The list of notifications is bounded too; expired scripted offers
        // must not keep a sender alive indefinitely.
        self.offers.retain(|id, _| world.notifications.list.iter().any(|n| n.id == *id));
        self.destinations
            .retain(|id, _| world.notifications.list.iter().any(|n| n.id == *id));
        if !self.enabled {
            self.offers.clear();
            self.destinations.clear();
            self.asked_groups.clear();
            while !self.pending.is_empty() {
                self.fallback(&mut out);
            }
            return out;
        }
        if let Some((_, since, offer)) = self.mutation {
            if now.duration_since(since) < TIMEOUT {
                return out;
            }
            self.mutation = None;
            log::warn!("received item filing: inventory operation timed out");
            if self.pending.front().is_some_and(|p| Some(p.offer) == offer) {
                self.fallback(&mut out);
            }
        }
        let Some(pending) = self.pending.front() else {
            self.cleanup(&mut world.inventory, now, &mut out);
            return out;
        };
        if now.duration_since(pending.since) >= TIMEOUT {
            log::warn!("received item filing: name or inventory unavailable");
            self.fallback(&mut out);
            return out;
        }
        if let Delivery::Item { id, .. } = pending.delivery {
            if actions::in_type(&world.inventory, id, 14) || world.mutes.is_muted_id(&pending.sender.id) {
                self.fallback(&mut out);
                return out;
            }
            if actions::parent(&world.inventory, id).is_none() {
                self.pending.rotate_left(1);
                return out;
            }
        }
        let sender = pending.sender.clone();
        let accepted = matches!(pending.delivery, Delivery::Accept(_));
        // the properties of the candidates may never come: after a few seconds
        // the offer is matched with the ones that did
        let late = now.duration_since(pending.since) >= OBJECT_WAIT;
        let placed = match sender.place.filter(|_| accepted && self.same_folder) {
            Some(place) => self.placed_folder(world, &sender, place, late, &mut out),
            None => Placed::Normal,
        };
        if matches!(placed, Placed::Wait) {
            self.pending.rotate_left(1);
            return out;
        }
        let parent = 'folder: {
            if let Placed::Use(folder) = placed {
                break 'folder folder;
            }
            // A stored offer, or one that came while the region's name was
            // unknown, has no region of its own: it keeps its sender's folder.
            let region = (self.naming.by_region && !sender.region.trim().is_empty()).then(|| sender.region.clone());
            let by_region = region.is_some();
            let name = if let Some(region) = region {
                Some(region)
            } else if sender.group {
                let name = world
                    .groups
                    .groups
                    .iter()
                    .find(|g| g.id == sender.id)
                    .map(|g| g.name.clone())
                    .or_else(|| world.search.groups.get(&sender.id).map(|g| g.name.clone()));
                if name.is_none() && self.asked_groups.insert(sender.id) {
                    world.search.request_group(sender.id);
                }
                name
            } else {
                world
                    .social
                    .avatar_names
                    .get(&sender.id)
                    .filter(|n| !n.legacy_first.is_empty())
                    .map(|n| {
                        format!(
                            "{} {}",
                            n.legacy_first,
                            if n.legacy_last.is_empty() { "Resident" } else { &n.legacy_last }
                        )
                    })
                    .or_else(|| world.social.names.get(&sender.id).cloned())
                    .or_else(|| (!sender.legacy.is_empty()).then(|| sender.legacy.clone()))
            };
            let Some(mut name) = name else {
                self.pending.rotate_left(1);
                return out;
            };
            if !by_region && !sender.group && !name.contains(' ') {
                name.push_str(" Resident");
            }
            let name = folder_name(&name, sender.received, self.naming.date);
            if name.trim().is_empty() || name.chars().any(|c| c.is_control() || matches!(c, '/' | '\\')) {
                log::warn!("received item filing: invalid folder name");
                self.fallback(&mut out);
                return out;
            }
            let inv = &mut world.inventory;
            let mut parent = inv.root;
            for part in [super::bridge::FOLDER, FOLDER, &name] {
                inv.request(parent);
                if !inv.folders.get(&parent).is_some_and(|f| f.state == FetchState::Fetched) {
                    return out;
                }
                let Some(id) = child(inv, parent, part) else {
                    self.create(parent, part, now, &mut out);
                    return out;
                };
                parent = id;
            }
            parent
        };
        let inv = &mut world.inventory;
        // A scripted offer does not identify the delivered UUID. Its initial
        // contents distinguish the new receipt from older gifts in this folder.
        if accepted {
            inv.request(parent);
            if !inv.folders.get(&parent).is_some_and(|f| f.state == FetchState::Fetched) {
                return out;
            }
        }
        let Some(pending) = self.pending.pop_front() else { return out };
        match pending.delivery {
            Delivery::Accept(mut command) => {
                if let NetCommand::SendImDialog { bucket, .. } = command.as_mut() {
                    *bucket = parent.as_bytes().to_vec();
                }
                self.awaiting.insert(parent, now);
                if self.receipts.len() < LIMIT {
                    self.receipts.push(Receipt::Scripted {
                        parent,
                        previous: inv
                            .folders
                            .get(&parent)
                            .into_iter()
                            .flat_map(|f| f.children.iter().chain(&f.items))
                            .copied()
                            .collect(),
                    });
                }
                out.push(*command);
            }
            Delivery::Item { id, folder, answer } => {
                if self.receipts.len() < LIMIT {
                    self.receipts.push(Receipt::Item(id));
                }
                // Keep also reports this destination: the type's default folder
                // must never override filing, whichever answer/move arrives first.
                if let Some(mut command) = answer {
                    if let NetCommand::SendImDialog { bucket, .. } = command.as_mut() {
                        *bucket = parent.as_bytes().to_vec();
                    }
                    out.push(*command);
                } else if self.destinations.len() < LIMIT {
                    self.destinations.insert(pending.offer, parent);
                }
                let Some(source) = actions::parent(inv, id) else { return out };
                // A folder stays intact. No copy, re-upload or permission change.
                if source != parent && !actions::under(inv, parent, id) && !actions::in_type(inv, id, 14) {
                    if self.moves.len() >= LIMIT {
                        log::warn!("received item filing: too many unacknowledged moves");
                        return out;
                    }
                    let request = Uuid::new_v4();
                    self.moves.insert(
                        request,
                        Moving {
                            offer: pending.offer,
                            id,
                            asset_type: if folder {
                                super::notifications::AT_CATEGORY
                            } else {
                                inv.items.get(&id).map_or(-1, |item| item.asset_type as i8)
                            },
                            declined: false,
                        },
                    );
                    self.mutation = Some((request, now, None));
                    self.awaiting.insert(parent, now);
                    out.push(NetCommand::EditInventory {
                        request,
                        change: Mutation {
                            operations: vec![Operation::Patch {
                                id,
                                folder,
                                body: aurora_llsd::llsd_map! { "parent_id" => parent },
                            }],
                            refresh: vec![source, parent],
                            ..Default::default()
                        },
                    });
                }
            }
        }
        out
    }
}

#[cfg(test)]
mod tests;

impl World {
    pub fn file_received_items(&mut self, now: Instant) -> Vec<NetCommand> {
        let mut filing = std::mem::take(&mut self.received_items);
        let out = filing.update(self, now);
        self.received_items = filing;
        out
    }

    pub fn received_items_event(&mut self, event: &NetEvent) -> bool {
        let NetEvent::InventoryEdited { request, result } = event else {
            return false;
        };
        let owns_mutation = self.received_items.mutation.is_some_and(|(id, _, _)| id == *request);
        let movement = self.received_items.moves.remove(request);
        if !owns_mutation && movement.is_none() {
            return false;
        }
        let offer = owns_mutation
            .then(|| self.received_items.mutation.and_then(|(_, _, offer)| offer))
            .flatten();
        if owns_mutation {
            self.received_items.mutation = None;
        }
        match result {
            Ok(reply) => {
                self.inventory.apply(reply.contents.clone());
                self.inventory.created_folders(reply.folders.clone());
            }
            Err(reason) => {
                log::warn!("received item filing failed: {reason}");
                let mut fallback = Vec::new();
                if self.received_items.pending.front().is_some_and(|p| Some(p.offer) == offer) {
                    self.received_items.fallback(&mut fallback);
                }
                self.groups.out.extend(fallback);
            }
        }
        if let Some(movement) = movement.filter(|m| m.declined) {
            self.discard_offer(movement.asset_type, movement.id);
        }
        true
    }

    /// Notify the Marketplace deliveries the Received badge just found
    /// (`marketplace_deliveries`, #752), named as the inventory shows them.
    pub fn notify_deliveries(&mut self, ids: &[Uuid]) -> Option<u64> {
        let inv = &self.inventory;
        let mut named: Vec<(Uuid, String)> = ids
            .iter()
            .filter_map(|id| {
                let name = inv.folders.get(id).map(|f| f.info.name.clone());
                Some((*id, name.or_else(|| inv.items.get(id).map(|item| item.name.clone()))?))
            })
            .collect();
        // the badge finds them in no particular order
        named.sort_by_cached_key(|(_, name)| crate::natural_order::key(name));
        let inbox = actions::system(inv, 50).unwrap_or(inv.root);
        self.notifications.push_deliveries(&named, inbox)
    }
}

/// Offline fixture using the actual offer, delayed-fetch and filing paths.
pub fn demo(world: &mut World) {
    use aurora_net::inventory::{InvFolder, InvItem};
    super::inventory::demo::seed_received(&mut world.inventory, world.agent_id);
    world.received_items.enabled = true;
    for (number, kind, first, last, offline) in [
        (91_001, 0, "Example", "Resident", false),
        (91_002, 6, "Example", "Resident", true),
        (91_003, 8, "Alice", "Example", false),
    ] {
        let id = Uuid::from_u128(number);
        let sender = Uuid::from_u128(if first == "Example" { 91_100 } else { 91_101 });
        world.social.avatar_names.on_legacy(sender, first, last);
        let name = aurora_i18n::tr!("received-filing-demo-gift").to_owned();
        let mut bucket = vec![kind];
        bucket.extend_from_slice(id.as_bytes());
        world.apply(NetEvent::InstantMessage(InstantMessage {
            from_agent_id: sender,
            from_name: format!("{first} {last}"),
            to_agent_id: world.agent_id,
            dialog: im::INVENTORY_OFFERED,
            session_id: Uuid::from_u128(number + 1000),
            message: name.clone(),
            offline,
            from_group: false,
            binary_bucket: bucket,
            timestamp: 0,
        }));
        let parent = actions::system(&world.inventory, i32::from(kind)).unwrap_or(world.inventory.root);
        if kind == 8 {
            world.inventory.created_folders(vec![InvFolder {
                id,
                parent: world.inventory.root,
                name,
                type_default: -1,
                ..Default::default()
            }]);
            world.inventory.add_items(vec![InvItem {
                id: Uuid::from_u128(91_004),
                parent: id,
                name: aurora_i18n::tr!("received-filing-demo-photo").into(),
                asset_type: 0,
                inv_type: 0,
                owner: world.agent_id,
                ..Default::default()
            }]);
        } else {
            world.inventory.add_items(vec![InvItem {
                id,
                parent,
                name,
                asset_type: i32::from(kind),
                inv_type: i32::from(kind),
                owner: world.agent_id,
                ..Default::default()
            }]);
        }
    }
    let owner = Uuid::from_u128(91_102);
    world.social.avatar_names.on_legacy(owner, "Owner", "Resident");
    world.apply(NetEvent::InstantMessage(InstantMessage {
        from_agent_id: owner,
        from_name: "Gift dispenser".into(),
        to_agent_id: world.agent_id,
        dialog: im::TASK_INVENTORY_OFFERED,
        session_id: Uuid::from_u128(91_200),
        message: aurora_i18n::tr!("received-filing-demo-gift").into(),
        offline: true,
        from_group: false,
        binary_bucket: vec![6],
        timestamp: 0,
    }));
    if let Some(id) = world.notifications.list.last().map(|n| n.id) {
        let (commands, _) = world.respond_notification(id, super::notifications::Response::Accept);
        world.groups.out.extend(commands);
    }
}

pub fn demo_accept(world: &mut World, command: &NetCommand) -> bool {
    let NetCommand::SendImDialog {
        dialog: im::TASK_INVENTORY_ACCEPTED,
        id,
        bucket,
        ..
    } = command
    else {
        return false;
    };
    if *id != Uuid::from_u128(91_200) {
        return false;
    }
    if let Ok(parent) = Uuid::from_slice(bucket) {
        world.inventory.add_items(vec![aurora_net::inventory::InvItem {
            id: Uuid::from_u128(91_005),
            parent,
            name: aurora_i18n::tr!("received-filing-demo-object").into(),
            asset_type: 6,
            inv_type: 6,
            owner: world.agent_id,
            ..Default::default()
        }]);
    }
    true
}
