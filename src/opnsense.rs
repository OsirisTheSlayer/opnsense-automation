use std::net::Ipv4Addr;
use std::time::Duration;

use reqwest::Client as Http;
use serde::Serialize;
use serde_json::{json, Map, Value};

pub type Error = Box<dyn std::error::Error + Send + Sync>;
pub type Result<T> = std::result::Result<T, Error>;

#[derive(Clone, Serialize)]
pub struct Entry {
    pub address: String,
    pub mac: String,
    pub hostname: String,
    pub is_static: bool,
    pub uuid: Option<String>, // reservation uuid, only set for static entries
}

#[derive(Clone)]
pub struct Client {
    http: Http,
    base: String,
    key: String,
    secret: String,
}

fn s(v: &Value, k: &str) -> String {
    v.get(k).and_then(Value::as_str).unwrap_or("").to_string()
}

fn rows(v: &Value) -> &[Value] {
    v.get("rows")
        .and_then(Value::as_array)
        .map(|a| a.as_slice())
        .unwrap_or(&[])
}

fn in_subnet(ip: Ipv4Addr, cidr: &str) -> bool {
    let Some((net, len)) = cidr.split_once('/') else { return false };
    let (Ok(net), Ok(len)) = (net.parse::<Ipv4Addr>(), len.parse::<u32>()) else { return false };
    if len > 32 {
        return false;
    }
    let mask = if len == 0 { 0 } else { u32::MAX << (32 - len) };
    u32::from(ip) & mask == u32::from(net) & mask
}

fn valid_uuid(id: &str) -> bool {
    !id.is_empty() && id.chars().all(|c| c.is_ascii_hexdigit() || c == '-')
}

impl Client {
    pub fn new(url: &str, key: String, secret: String, insecure: bool) -> Result<Self> {
        let http = Http::builder()
            .danger_accept_invalid_certs(insecure)
            .timeout(Duration::from_secs(15))
            .build()?;
        Ok(Self {
            http,
            base: format!("{}/api/kea", url.trim_end_matches('/')),
            key,
            secret,
        })
    }

    async fn post(&self, path: &str, body: Value) -> Result<Value> {
        let resp = self
            .http
            .post(format!("{}/{}", self.base, path))
            .basic_auth(&self.key, Some(&self.secret))
            .json(&body)
            .send()
            .await?
            .error_for_status()?;
        Ok(resp.json::<Value>().await?)
    }

    async fn search(&self, path: &str) -> Result<Value> {
        self.post(path, json!({ "current": 1, "rowCount": 1000 })).await
    }

    fn expect(res: &Value, ok: &str) -> Result<()> {
        if res.get("result").and_then(Value::as_str) == Some(ok) {
            Ok(())
        } else {
            Err(format!("OPNsense returned: {res}").into())
        }
    }

    async fn reconfigure(&self) -> Result<()> {
        self.post("service/reconfigure", json!({})).await?;
        Ok(())
    }

    /// Static reservations first, then dynamic leases whose MAC has no reservation.
    pub async fn get_entries(&self) -> Result<Vec<Entry>> {
        let reservations = self.search("dhcpv4/searchReservation").await?;
        let leases = self.search("leases4/search").await?;

        let mut entries: Vec<Entry> = rows(&reservations)
            .iter()
            .map(|r| Entry {
                address: s(r, "ip_address"),
                mac: s(r, "hw_address").to_lowercase(),
                hostname: s(r, "hostname"),
                is_static: true,
                uuid: Some(s(r, "uuid")),
            })
            .collect();

        for l in rows(&leases) {
            let mac = s(l, "hwaddr").to_lowercase();
            if entries.iter().any(|e| e.mac == mac) {
                continue;
            }
            entries.push(Entry {
                address: s(l, "address"),
                mac,
                hostname: s(l, "hostname"),
                is_static: false,
                uuid: None,
            });
        }

        entries.sort_by_key(|e| e.address.parse::<Ipv4Addr>().map(u32::from).unwrap_or(u32::MAX));
        Ok(entries)
    }

    async fn subnet_uuid_for(&self, ip: Ipv4Addr) -> Result<String> {
        let res = self.search("dhcpv4/searchSubnet").await?;
        rows(&res)
            .iter()
            .find(|r| in_subnet(ip, &s(r, "subnet")))
            .map(|r| s(r, "uuid"))
            .ok_or_else(|| format!("no Kea subnet contains {ip}").into())
    }

    pub async fn create_reservation(&self, mac: &str, address: &str, hostname: &str) -> Result<()> {
        let ip: Ipv4Addr = address.parse().map_err(|_| format!("invalid IPv4: {address}"))?;
        let subnet = self.subnet_uuid_for(ip).await?;
        let res = self
            .post(
                "dhcpv4/addReservation",
                json!({ "reservation": {
                    "subnet": subnet,
                    "ip_address": address,
                    "hw_address": mac,
                    "hostname": hostname,
                }}),
            )
            .await?;
        Self::expect(&res, "saved")?;
        self.reconfigure().await
    }

    pub async fn update_reservation(
        &self,
        uuid: &str,
        address: Option<String>,
        hostname: Option<String>,
    ) -> Result<()> {
        if !valid_uuid(uuid) {
            return Err("invalid id".into());
        }
        let mut fields = Map::new();
        if let Some(a) = address {
            a.parse::<Ipv4Addr>().map_err(|_| format!("invalid IPv4: {a}"))?;
            fields.insert("ip_address".into(), a.into());
        }
        if let Some(h) = hostname {
            fields.insert("hostname".into(), h.into());
        }
        let res = self
            .post(&format!("dhcpv4/setReservation/{uuid}"), json!({ "reservation": fields }))
            .await?;
        Self::expect(&res, "saved")?;
        self.reconfigure().await
    }

    pub async fn delete_reservation(&self, uuid: &str) -> Result<()> {
        if !valid_uuid(uuid) {
            return Err("invalid id".into());
        }
        let res = self.post(&format!("dhcpv4/delReservation/{uuid}"), json!({})).await?;
        Self::expect(&res, "deleted")?;
        self.reconfigure().await
    }
}