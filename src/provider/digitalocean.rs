use std::sync::Mutex;

use time::OffsetDateTime;

use anyhow::{anyhow, Context, Result};
use serde::Deserialize;
use serde_json::{json, Value};

use super::{Cloud, Machine};
use crate::secret;

const API: &str = "https://api.digitalocean.com/v2";
const PER_PAGE: &str = "200";
const TAG: &str = "forgejo-actions-orchestrator";

pub struct DigitalOcean {
	http: reqwest::Client,
	token: String,
	key_ids: Mutex<Vec<(String, i64)>>,
}

#[derive(Deserialize)]
struct Created {
	droplet: Droplet,
}

#[derive(Deserialize)]
struct Listed {
	droplets: Vec<Droplet>,
	#[serde(default)]
	links: Links,
}

#[derive(Deserialize)]
struct Droplet {
	id: i64,
	#[serde(default)]
	name: String,
	#[serde(default)]
	created_at: Option<String>,
}

#[derive(Deserialize)]
struct Keys {
	ssh_keys: Vec<Key>,
	#[serde(default)]
	links: Links,
}

#[derive(Deserialize)]
struct Key {
	id: i64,
	name: String,
}

#[derive(Deserialize, Default)]
struct Links {
	#[serde(default)]
	pages: Pages,
}

#[derive(Deserialize, Default)]
struct Pages {
	#[serde(default)]
	next: Option<String>,
}

impl DigitalOcean {
	pub fn from_env() -> Result<Self> {
		Ok(Self {
			http: super::http_client()?,
			token: secret::load("DIGITALOCEAN_TOKEN")?,
			key_ids: Mutex::new(Vec::new()),
		})
	}

	fn auth(&self) -> String {
		format!("Bearer {}", self.token)
	}

	async fn get<T: serde::de::DeserializeOwned>(
		&self,
		url: &str,
		first_page: bool,
		what: &str,
	) -> Result<T> {
		let mut request =
			self.http.get(url).header("Authorization", self.auth());
		if first_page {
			request = request.query(&[("per_page", PER_PAGE)]);
		}
		let response = request.send().await.with_context(|| what.to_owned())?;
		super::decode(response, what).await
	}

	/// The API takes key ids or fingerprints, never names
	async fn key_id(&self, name: &str) -> Result<i64> {
		if let Some(id) = self.cached_key_id(name) {
			return Ok(id);
		}
		let mut url = format!("{API}/account/keys");
		let mut first_page = true;
		loop {
			let page: Keys = self
				.get(&url, first_page, "digitalocean: listing SSH keys")
				.await?;
			if let Some(id) = key_named(&page.ssh_keys, name) {
				if let Ok(mut cache) = self.key_ids.lock() {
					cache.push((name.to_owned(), id));
				}
				return Ok(id);
			}
			match page.links.pages.next {
				Some(next) => url = next,
				None => break,
			}
			first_page = false;
		}
		Err(anyhow!(
			"digitalocean: the account has no SSH key named {name:?}"
		))
	}

	fn cached_key_id(&self, name: &str) -> Option<i64> {
		let cache = self.key_ids.lock().ok()?;
		cache
			.iter()
			.find(|(cached, _)| cached == name)
			.map(|(_, id)| *id)
	}
}

impl Cloud for DigitalOcean {
	async fn create(
		&self,
		name: &str,
		plan: &str,
		location: &str,
		image: &str,
		ssh_key: Option<&str>,
		user_data: &str,
	) -> Result<Machine> {
		let key_id = match ssh_key {
			Some(key) => Some(self.key_id(key).await?),
			None => None,
		};
		let body = create_body(name, plan, location, image, key_id, user_data);
		let response = self
			.http
			.post(format!("{API}/droplets"))
			.header("Authorization", self.auth())
			.json(&body)
			.send()
			.await
			.context("digitalocean: creating droplet")?;
		let created: Created =
			super::decode(response, "digitalocean: creating droplet").await?;
		Ok(Machine {
			id: created.droplet.id.to_string(),
			name: name.to_owned(),
			created_at: Some(OffsetDateTime::now_utc()),
		})
	}

	async fn destroy(&self, id: &str) -> Result<()> {
		let response = self
			.http
			.delete(format!("{API}/droplets/{id}"))
			.header("Authorization", self.auth())
			.send()
			.await
			.context("digitalocean: deleting droplet")?;
		super::expect_gone(response, "digitalocean: deleting droplet").await
	}

	async fn list(&self, prefix: &str) -> Result<Vec<Machine>> {
		let mut machines = Vec::new();
		let mut url = format!("{API}/droplets");
		let mut first_page = true;
		loop {
			let page: Listed = self
				.get(&url, first_page, "digitalocean: listing droplets")
				.await?;
			machines.extend(machines_named(page.droplets, prefix));
			match page.links.pages.next {
				Some(next) => url = next,
				None => break,
			}
			first_page = false;
		}
		Ok(machines)
	}
}

/// The agent only serves the control panel's web console
fn create_body(
	name: &str,
	plan: &str,
	location: &str,
	image: &str,
	key_id: Option<i64>,
	user_data: &str,
) -> Value {
	let image = image
		.parse::<i64>()
		.map_or_else(|_| json!(image), |snapshot| json!(snapshot));
	let mut body = json!({
		"name": name,
		"region": location,
		"size": plan,
		"image": image,
		"user_data": user_data,
		"tags": [TAG],
		"with_droplet_agent": false,
	});
	if let Some(id) = key_id {
		body["ssh_keys"] = json!([id]);
	}
	body
}

fn key_named(keys: &[Key], name: &str) -> Option<i64> {
	keys.iter().find(|key| key.name == name).map(|key| key.id)
}

fn machines_named(droplets: Vec<Droplet>, prefix: &str) -> Vec<Machine> {
	droplets
		.into_iter()
		.filter(|droplet| droplet.name.starts_with(prefix))
		.map(|droplet| Machine {
			id: droplet.id.to_string(),
			name: droplet.name,
			created_at: droplet
				.created_at
				.as_deref()
				.and_then(super::timestamp),
		})
		.collect()
}

#[cfg(test)]
mod tests {
	use super::*;

	fn body(image: &str, key_id: Option<i64>) -> Value {
		create_body(
			"og-debian-8c16g-digitalocean-abc",
			"c-8",
			"ams3",
			image,
			key_id,
			"#cloud-config\n",
		)
	}

	#[test]
	fn sends_user_data_as_plain_text() {
		assert_eq!(body("debian-12-x64", None)["user_data"], "#cloud-config\n");
	}

	#[test]
	fn sends_an_image_slug_as_a_string_and_a_snapshot_id_as_a_number() {
		assert_eq!(
			body("debian-12-x64", None)["image"],
			json!("debian-12-x64")
		);
		assert_eq!(body("123456789", None)["image"], json!(123456789));
	}

	#[test]
	fn installs_no_droplet_agent_and_tags_every_droplet() {
		let body = body("debian-12-x64", None);
		assert_eq!(body["with_droplet_agent"], json!(false));
		assert_eq!(body["tags"], json!([TAG]));
	}

	#[test]
	fn passes_the_key_by_id_only_when_one_is_configured() {
		assert!(body("debian-12-x64", None).get("ssh_keys").is_none());
		assert_eq!(body("debian-12-x64", Some(42))["ssh_keys"], json!([42]));
	}

	#[test]
	fn finds_a_key_by_its_exact_name() {
		let keys = vec![
			Key {
				id: 1,
				name: "open-grind-ci-old".into(),
			},
			Key {
				id: 2,
				name: "open-grind-ci".into(),
			},
		];
		assert_eq!(key_named(&keys, "open-grind-ci"), Some(2));
		assert_eq!(key_named(&keys, "missing"), None);
	}

	#[test]
	fn reads_a_listing_page_and_keeps_only_prefixed_droplets() {
		let page: Listed = serde_json::from_str(
			r#"{
				"droplets": [
					{ "id": 101, "name": "og-debian-8c16g-digitalocean-a", "created_at": "2026-12-17T18:00:00Z" },
					{ "id": 102, "name": "someone-elses-droplet", "created_at": "2026-12-17T18:00:00Z" }
				],
				"links": { "pages": { "next": "https://api.digitalocean.com/v2/droplets?page=2&per_page=200" } },
				"meta": { "total": 201 }
			}"#,
		)
		.unwrap();
		assert!(page.links.pages.next.is_some());
		let machines = machines_named(page.droplets, "og-");
		assert_eq!(machines.len(), 1);
		assert_eq!(machines[0].id, "101");
		assert!(machines[0].created_at.is_some());
	}

	#[test]
	fn reads_the_last_listing_page_without_a_next_link() {
		let page: Listed = serde_json::from_str(
			r#"{ "droplets": [], "links": {}, "meta": { "total": 0 } }"#,
		)
		.unwrap();
		assert!(page.links.pages.next.is_none());
	}
}
