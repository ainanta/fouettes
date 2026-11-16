//! Enrollment certificate issuance and TLS 1.3 client configuration.
//! Enrollment 证书签发与 TLS 1.3 客户端配置。

use std::fmt::{Display, Formatter};
use std::fs::{self, File, OpenOptions};
use std::io::{BufReader, Write};
use std::path::{Path, PathBuf};
use std::str::FromStr;

use rand::Rng;
use rcgen::{
    BasicConstraints, CertificateParams, CustomExtension, DistinguishedName, DnType,
    ExtendedKeyUsagePurpose, IsCa, Issuer, KeyPair, KeyUsagePurpose, SerialNumber, PKCS_ED25519,
};
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::{ClientConfig, RootCertStore};
use time::{Duration, OffsetDateTime};
use x509_parser::parse_x509_certificate;

/// Summary: object identifier for the UTF-8 key-class extension.
/// key_class UTF-8 扩展的对象标识符。
pub const KEY_CLASS_OID: &[u64] = &[1, 3, 6, 1, 4, 1, 57264, 1, 1];
/// Summary: object identifier for the UTF-8 node-class extension.
/// node_class UTF-8 扩展的对象标识符。
pub const NODE_CLASS_OID: &[u64] = &[1, 3, 6, 1, 4, 1, 57264, 1, 2];

const CA_CERTIFICATE_FILE: &str = "ca-cert.pem";
const CA_PRIVATE_KEY_FILE: &str = "ca-key.pem";
const REVOCATIONS_FILE: &str = "revoked.txt";
const KEY_CLASS_OID_TEXT: &str = "1.3.6.1.4.1.57264.1.1";
const CA_VALIDITY_DAYS: i64 = 3650;
const LEAF_VALIDITY_DAYS: i64 = 365;
const SERIAL_BYTES: usize = 16;

/// Summary: key classes that can be issued during M0.
/// M0 阶段允许签发的密钥类别。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum KeyClass {
    Operations,
    Development,
}

impl KeyClass {
    /// Summary: returns the stable certificate-extension representation.
    /// 返回证书扩展使用的稳定表示。
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Operations => "operations",
            Self::Development => "development",
        }
    }
}

impl FromStr for KeyClass {
    type Err = PkiError;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value {
            "operations" => Ok(Self::Operations),
            "development" => Ok(Self::Development),
            _ => Err(PkiError::new(
                "key_class must be operations or development during M0",
            )),
        }
    }
}

/// Summary: filesystem inputs for an outbound mutual-TLS client.
/// 出向双向 TLS 客户端的文件系统输入。
#[derive(Clone, Debug)]
pub struct ClientTlsPaths {
    pub ca_certificate: PathBuf,
    pub certificate: PathBuf,
    pub private_key: PathBuf,
}

/// Summary: enrollment or TLS configuration failure without key-material contents.
/// 不含密钥材料内容的 enrollment 或 TLS 配置错误。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct PkiError {
    message: String,
}

impl PkiError {
    fn new(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
        }
    }
}

impl Display for PkiError {
    fn fmt(&self, formatter: &mut Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl std::error::Error for PkiError {}

/// Summary: creates a new Ed25519 enrollment CA and an empty revocation list.
/// 创建新的 Ed25519 enrollment CA 与空吊销列表。
/// Params: output_dir is created with mode 0700 and existing directories must already be 0700.
/// output_dir 以 0700 创建；已存在目录必须已是 0700。
/// Errors: existing key material is never overwritten; invalid directory permissions are rejected.
/// 已有密钥材料绝不覆盖；目录权限不合规时拒绝。
/// Side effects: writes ca-cert.pem, ca-key.pem (0600), and revoked.txt.
/// 写入 ca-cert.pem、ca-key.pem（0600）与 revoked.txt。
pub fn initialize_ca(output_dir: &Path) -> Result<(), PkiError> {
    prepare_private_directory(output_dir)?;
    let now = OffsetDateTime::now_utc();
    let mut params = CertificateParams::new(vec!["localhost".to_owned()])
        .map_err(|_| PkiError::new("could not construct CA subject alternative name"))?;
    params.distinguished_name = DistinguishedName::new();
    params
        .distinguished_name
        .push(DnType::CommonName, "Fouettes Enrollment CA");
    params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    params.key_usages = vec![
        KeyUsagePurpose::KeyCertSign,
        KeyUsagePurpose::CrlSign,
        KeyUsagePurpose::DigitalSignature,
    ];
    params.serial_number = Some(random_serial());
    params.not_before = now;
    params.not_after = now + Duration::days(CA_VALIDITY_DAYS);
    let key = KeyPair::generate_for(&PKCS_ED25519)
        .map_err(|_| PkiError::new("could not generate CA key"))?;
    let certificate = params
        .self_signed(&key)
        .map_err(|_| PkiError::new("could not self-sign CA certificate"))?;
    write_new_file(
        &output_dir.join(CA_CERTIFICATE_FILE),
        certificate.pem().as_bytes(),
        0o600,
    )?;
    write_new_file(
        &output_dir.join(CA_PRIVATE_KEY_FILE),
        key.serialize_pem().as_bytes(),
        0o600,
    )?;
    write_new_file(&output_dir.join(REVOCATIONS_FILE), &[], 0o600)?;
    Ok(())
}

/// Summary: issues an M0 client certificate with key-class and node-class extensions.
/// 签发携带 key_class 与 node_class 扩展的 M0 客户端证书。
/// Params: identity becomes both common name and DNS SAN; node_class is a non-empty ASCII label.
/// identity 同时作为通用名与 DNS SAN；node_class 为非空 ASCII 标签。
/// Errors: reserved key classes, malformed labels, existing outputs, and CA loading failures are rejected.
/// 预留密钥类别、非法标签、已存在输出及 CA 加载失败均被拒绝。
/// Side effects: writes <identity>-cert.pem and <identity>-key.pem with mode 0600.
/// 写入 <identity>-cert.pem 与 <identity>-key.pem，权限为 0600。
pub fn issue_certificate(
    ca_certificate: &Path,
    ca_private_key: &Path,
    identity: &str,
    key_class: KeyClass,
    node_class: &str,
    output_dir: &Path,
) -> Result<(), PkiError> {
    validate_label(identity, "identity")?;
    validate_label(node_class, "node_class")?;
    prepare_private_directory(output_dir)?;
    let ca_pem = read_text(ca_certificate, "could not read CA certificate")?;
    let ca_key_pem = read_text(ca_private_key, "could not read CA private key")?;
    let ca_key = KeyPair::from_pem(&ca_key_pem)
        .map_err(|_| PkiError::new("could not parse CA private key"))?;
    let issuer = Issuer::from_ca_cert_pem(&ca_pem, ca_key)
        .map_err(|_| PkiError::new("could not parse CA certificate"))?;
    let now = OffsetDateTime::now_utc();
    let mut params = CertificateParams::new(vec![identity.to_owned()])
        .map_err(|_| PkiError::new("identity is not a valid DNS SAN"))?;
    params.distinguished_name = DistinguishedName::new();
    params.distinguished_name.push(DnType::CommonName, identity);
    params.is_ca = IsCa::NoCa;
    params.serial_number = Some(random_serial());
    params.not_before = now;
    params.not_after = now + Duration::days(LEAF_VALIDITY_DAYS);
    params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
    params.extended_key_usages = vec![
        ExtendedKeyUsagePurpose::ClientAuth,
        ExtendedKeyUsagePurpose::ServerAuth,
    ];
    params.custom_extensions = vec![
        CustomExtension::from_oid_content(KEY_CLASS_OID, key_class.as_str().as_bytes().to_vec()),
        CustomExtension::from_oid_content(NODE_CLASS_OID, node_class.as_bytes().to_vec()),
    ];
    let key = KeyPair::generate_for(&PKCS_ED25519)
        .map_err(|_| PkiError::new("could not generate certificate key"))?;
    let certificate = params
        .signed_by(&key, &issuer)
        .map_err(|_| PkiError::new("could not sign certificate"))?;
    write_new_file(
        &output_dir.join(format!("{identity}-cert.pem")),
        certificate.pem().as_bytes(),
        0o600,
    )?;
    write_new_file(
        &output_dir.join(format!("{identity}-key.pem")),
        key.serialize_pem().as_bytes(),
        0o600,
    )?;
    Ok(())
}

/// Summary: appends a certificate serial to the static revocation list once.
/// 将证书序列号幂等追加到静态吊销列表。
/// Errors: malformed certificates or revocation entries are rejected.
/// 畸形证书或吊销条目会被拒绝。
/// Side effects: creates or updates the revocation file; Hub reloads it at startup.
/// 创建或更新吊销文件；Hub 启动时重新加载。
pub fn revoke_certificate(certificate: &Path, revocations: &Path) -> Result<String, PkiError> {
    let serial = certificate_serial(certificate)?;
    let existing = match fs::read_to_string(revocations) {
        Ok(contents) => contents,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(_) => return Err(PkiError::new("could not read revocation list")),
    };
    let mut serials = parse_revocations(&existing)?;
    if !serials.contains(&serial) {
        serials.push(serial.clone());
    }
    let mut output = serials.join("\n");
    if !output.is_empty() {
        output.push('\n');
    }
    write_new_or_existing_file(revocations, output.as_bytes(), 0o600)?;
    Ok(serial)
}

/// Summary: loads a client configuration that requires a certificate and only negotiates TLS 1.3.
/// 加载要求客户端证书且仅协商 TLS 1.3 的客户端配置。
/// Errors: unreadable or malformed PEM, an empty trust store, or a mismatched private key is rejected.
/// 不可读或畸形 PEM、空信任库、私钥不匹配均被拒绝。
/// Invariants: no custom verifier or certificate-verification bypass is exposed.
/// 不变量：不暴露自定义验签器或跳过证书校验的入口。
pub fn load_client_config(paths: &ClientTlsPaths) -> Result<ClientConfig, PkiError> {
    let mut roots = RootCertStore::empty();
    for certificate in read_certificates(&paths.ca_certificate)? {
        roots
            .add(certificate)
            .map_err(|_| PkiError::new("could not add CA certificate to trust store"))?;
    }
    if roots.is_empty() {
        return Err(PkiError::new(
            "CA certificate file contains no certificates",
        ));
    }
    let certificates = read_certificates(&paths.certificate)?;
    if certificates.is_empty() {
        return Err(PkiError::new(
            "client certificate file contains no certificates",
        ));
    }
    let private_key = read_private_key(&paths.private_key)?;
    ClientConfig::builder_with_protocol_versions(&[&rustls::version::TLS13])
        .with_root_certificates(roots)
        .with_client_auth_cert(certificates, private_key)
        .map_err(|_| PkiError::new("client certificate and private key do not match"))
}

/// Summary: requires exactly one client-certificate key-class extension with the expected value.
/// 要求客户端证书恰好携带一个具有预期取值的 key_class 扩展。
/// Params: certificate names a public PEM certificate; expected is the required M0 key class.
/// certificate 指向公开 PEM 证书；expected 为要求的 M0 密钥类别。
/// Errors: unreadable or malformed certificates, missing or duplicate extensions, and class mismatches are rejected.
/// 不可读或畸形证书、缺失或重复扩展及类别不匹配均被拒绝。
/// Invariants: only public certificate data is read; diagnostics never contain private key material.
/// 不变量：仅读取公开证书数据；诊断绝不包含私钥材料。
/// Side effects: opens the certificate file read-only. 副作用：以只读方式打开证书文件。
pub fn require_key_class(certificate: &Path, expected: KeyClass) -> Result<(), PkiError> {
    let certificates = read_certificates(certificate)?;
    let certificate = certificates
        .first()
        .ok_or_else(|| PkiError::new("certificate file contains no certificates"))?;
    let (_, parsed) = parse_x509_certificate(certificate)
        .map_err(|_| PkiError::new("could not parse X.509 certificate"))?;
    let mut extensions = parsed
        .iter_extensions()
        .filter(|extension| extension.oid.to_id_string() == KEY_CLASS_OID_TEXT);
    let extension = extensions
        .next()
        .ok_or_else(|| PkiError::new("client certificate has no key_class extension"))?;
    if extensions.next().is_some() {
        return Err(PkiError::new(
            "client certificate has duplicate key_class extensions",
        ));
    }
    if extension.value != expected.as_str().as_bytes() {
        return Err(PkiError::new(format!(
            "client certificate key_class must be {}",
            expected.as_str()
        )));
    }
    Ok(())
}

fn read_certificates(path: &Path) -> Result<Vec<CertificateDer<'static>>, PkiError> {
    let file = File::open(path).map_err(|_| PkiError::new("could not open certificate file"))?;
    let mut reader = BufReader::new(file);
    let certificates = rustls_pemfile::certs(&mut reader)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| PkiError::new("could not parse certificate PEM"))?;
    Ok(certificates)
}

fn read_private_key(path: &Path) -> Result<PrivateKeyDer<'static>, PkiError> {
    let file = File::open(path).map_err(|_| PkiError::new("could not open private key file"))?;
    let mut reader = BufReader::new(file);
    rustls_pemfile::private_key(&mut reader)
        .map_err(|_| PkiError::new("could not parse private key PEM"))?
        .ok_or_else(|| PkiError::new("private key file contains no private key"))
}

fn certificate_serial(path: &Path) -> Result<String, PkiError> {
    let certificates = read_certificates(path)?;
    let certificate = certificates
        .first()
        .ok_or_else(|| PkiError::new("certificate file contains no certificates"))?;
    let (_, parsed) = parse_x509_certificate(certificate)
        .map_err(|_| PkiError::new("could not parse X.509 certificate"))?;
    Ok(hex_serial(parsed.raw_serial()))
}

fn parse_revocations(contents: &str) -> Result<Vec<String>, PkiError> {
    contents
        .lines()
        .filter(|line| !line.is_empty())
        .map(|line| {
            let normalized = line.to_ascii_lowercase();
            if normalized.is_empty()
                || normalized.len() > SERIAL_BYTES * 2
                || !normalized.bytes().all(|byte| byte.is_ascii_hexdigit())
            {
                Err(PkiError::new("revocation list contains an invalid serial"))
            } else {
                Ok(normalized.trim_start_matches('0').to_owned())
            }
        })
        .map(|result| {
            result.map(|serial| {
                if serial.is_empty() {
                    "0".to_owned()
                } else {
                    serial
                }
            })
        })
        .collect()
}

fn hex_serial(bytes: &[u8]) -> String {
    let encoded = bytes
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect::<String>();
    let trimmed = encoded.trim_start_matches('0');
    if trimmed.is_empty() {
        "0".to_owned()
    } else {
        trimmed.to_owned()
    }
}

fn random_serial() -> SerialNumber {
    let mut bytes = [0_u8; SERIAL_BYTES];
    rand::rng().fill(&mut bytes);
    bytes[0] &= 0x7F;
    if bytes.iter().all(|byte| *byte == 0) {
        bytes[SERIAL_BYTES - 1] = 1;
    }
    SerialNumber::from_slice(&bytes)
}

fn validate_label(value: &str, field: &str) -> Result<(), PkiError> {
    let valid = !value.is_empty()
        && value.len() <= 63
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.'))
        && !value.starts_with(['-', '.'])
        && !value.ends_with(['-', '.'])
        && !value.contains("..");
    if valid {
        Ok(())
    } else {
        Err(PkiError::new(format!("{field} is not a valid ASCII label")))
    }
}

fn read_text(path: &Path, message: &str) -> Result<String, PkiError> {
    fs::read_to_string(path).map_err(|_| PkiError::new(message))
}

fn prepare_private_directory(path: &Path) -> Result<(), PkiError> {
    if !path.exists() {
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            builder.mode(0o700);
        }
        builder
            .create(path)
            .map_err(|_| PkiError::new("could not create private directory"))?;
    }
    let metadata = fs::symlink_metadata(path)
        .map_err(|_| PkiError::new("could not inspect private directory"))?;
    if !metadata.is_dir() || metadata.file_type().is_symlink() {
        return Err(PkiError::new("private directory must be a real directory"));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if metadata.permissions().mode() & 0o777 != 0o700 {
            return Err(PkiError::new("private directory permissions must be 0700"));
        }
    }
    Ok(())
}

fn write_new_file(path: &Path, contents: &[u8], _mode: u32) -> Result<(), PkiError> {
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(_mode);
    }
    let mut file = options
        .open(path)
        .map_err(|_| PkiError::new("could not create output without overwriting"))?;
    file.write_all(contents)
        .map_err(|_| PkiError::new("could not write output file"))
}

fn write_new_or_existing_file(path: &Path, contents: &[u8], _mode: u32) -> Result<(), PkiError> {
    if fs::symlink_metadata(path).is_ok_and(|metadata| metadata.file_type().is_symlink()) {
        return Err(PkiError::new("revocation list must not be a symbolic link"));
    }
    let mut options = OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(_mode);
    }
    let mut file = options
        .open(path)
        .map_err(|_| PkiError::new("could not open revocation list for writing"))?;
    file.write_all(contents)
        .map_err(|_| PkiError::new("could not write revocation list"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn private_tempdir() -> tempfile::TempDir {
        let directory = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(directory.path(), fs::Permissions::from_mode(0o700)).unwrap();
        }
        directory
    }

    #[test]
    fn issue_certificate_when_m0_classes_are_used_encodes_identity_extensions() {
        let directory = private_tempdir();
        initialize_ca(directory.path()).unwrap();
        issue_certificate(
            &directory.path().join(CA_CERTIFICATE_FILE),
            &directory.path().join(CA_PRIVATE_KEY_FILE),
            "operations-key",
            KeyClass::Operations,
            "people",
            directory.path(),
        )
        .unwrap();
        let der = read_certificates(&directory.path().join("operations-key-cert.pem"))
            .unwrap()
            .remove(0);
        let (_, certificate) = parse_x509_certificate(&der).unwrap();
        let key_class = certificate
            .iter_extensions()
            .find(|extension| extension.oid.to_id_string() == "1.3.6.1.4.1.57264.1.1")
            .unwrap();
        let node_class = certificate
            .iter_extensions()
            .find(|extension| extension.oid.to_id_string() == "1.3.6.1.4.1.57264.1.2")
            .unwrap();
        assert_eq!(key_class.value, b"operations");
        assert_eq!(node_class.value, b"people");
        assert!(load_client_config(&ClientTlsPaths {
            ca_certificate: directory.path().join(CA_CERTIFICATE_FILE),
            certificate: directory.path().join("operations-key-cert.pem"),
            private_key: directory.path().join("operations-key-key.pem"),
        })
        .is_ok());
        assert!(require_key_class(
            &directory.path().join("operations-key-cert.pem"),
            KeyClass::Operations,
        )
        .is_ok());
        assert!(require_key_class(
            &directory.path().join("operations-key-cert.pem"),
            KeyClass::Development,
        )
        .is_err());
    }

    #[test]
    fn require_key_class_when_development_certificate_is_used_rejects_operations_only_caller() {
        let directory = private_tempdir();
        initialize_ca(directory.path()).unwrap();
        issue_certificate(
            &directory.path().join(CA_CERTIFICATE_FILE),
            &directory.path().join(CA_PRIVATE_KEY_FILE),
            "development-only",
            KeyClass::Development,
            "people",
            directory.path(),
        )
        .unwrap();
        let error = require_key_class(
            &directory.path().join("development-only-cert.pem"),
            KeyClass::Operations,
        )
        .unwrap_err();
        assert_eq!(
            error.to_string(),
            "client certificate key_class must be operations"
        );
    }

    #[test]
    fn require_key_class_when_extension_is_missing_or_duplicated_rejects_certificate() {
        let directory = private_tempdir();
        for (values, expected) in [
            (&[][..], "no key_class extension"),
            (
                &[&b"operations"[..], &b"operations"[..]][..],
                "duplicate key_class extensions",
            ),
        ] {
            let mut params = CertificateParams::new(vec!["localhost".to_owned()]).unwrap();
            params.custom_extensions = values
                .iter()
                .map(|value| CustomExtension::from_oid_content(KEY_CLASS_OID, value.to_vec()))
                .collect();
            let key = KeyPair::generate_for(&PKCS_ED25519).unwrap();
            let certificate = params.self_signed(&key).unwrap();
            let path = directory.path().join("custom-key-class-cert.pem");
            fs::write(&path, certificate.pem()).unwrap();
            let error = require_key_class(&path, KeyClass::Operations).unwrap_err();
            assert!(error.to_string().contains(expected));
        }
    }

    #[test]
    fn parse_key_class_when_class_is_reserved_rejects_issuance() {
        assert_eq!(
            KeyClass::from_str("emergency").unwrap_err().to_string(),
            "key_class must be operations or development during M0"
        );
        assert!(KeyClass::from_str("audit").is_err());
    }

    #[test]
    fn revoke_certificate_when_called_twice_writes_one_canonical_serial() {
        let directory = private_tempdir();
        initialize_ca(directory.path()).unwrap();
        issue_certificate(
            &directory.path().join(CA_CERTIFICATE_FILE),
            &directory.path().join(CA_PRIVATE_KEY_FILE),
            "development-key",
            KeyClass::Development,
            "people",
            directory.path(),
        )
        .unwrap();
        let certificate = directory.path().join("development-key-cert.pem");
        let revocations = directory.path().join(REVOCATIONS_FILE);
        let serial = revoke_certificate(&certificate, &revocations).unwrap();
        revoke_certificate(&certificate, &revocations).unwrap();
        assert_eq!(
            fs::read_to_string(revocations).unwrap(),
            format!("{serial}\n")
        );
    }

    #[test]
    fn load_client_config_when_private_key_does_not_match_rejects_configuration() {
        let directory = private_tempdir();
        initialize_ca(directory.path()).unwrap();
        for identity in ["operations-key", "development-key"] {
            issue_certificate(
                &directory.path().join(CA_CERTIFICATE_FILE),
                &directory.path().join(CA_PRIVATE_KEY_FILE),
                identity,
                KeyClass::Operations,
                "people",
                directory.path(),
            )
            .unwrap();
        }
        let result = load_client_config(&ClientTlsPaths {
            ca_certificate: directory.path().join(CA_CERTIFICATE_FILE),
            certificate: directory.path().join("operations-key-cert.pem"),
            private_key: directory.path().join("development-key-key.pem"),
        });
        assert_eq!(
            result.unwrap_err().to_string(),
            "client certificate and private key do not match"
        );
    }
}
