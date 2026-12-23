import Foundation
import CryptoKit

/// 一次性安全清理: 清除老版本 IPA 内置预置的"初始服务器"信息。
///
/// 历史版本曾把真实的主机/名称/账号/密码作为默认值打进 App, 并保存在用户设备
/// UserDefaults 中 (公开仓库 + 旧 IPA 均可读到)。新版本源码默认值已清空,
/// 但已安装设备上的旧数据不会自动消失, 因此启动时执行一次针对性清理。
///
/// 出于同样的泄露考虑, 待清除的值不在源码中明文出现, 只保存其 SHA256 摘要
/// 用于比对; 只清已知预置值, 不动用户自己填写的其他配置。
enum CredentialSanitizer {
    private static let doneKey = "serverhub.credentialSanitize.v1"
    private static let appConfigKey = "serverhub.appConfig"
    private static let legacyKey = "serverhub.serverConfig"
    private static let qbKey = "serverhub.qbConfig"
    private static let qbVersionKey = "serverhub.qbConfigVersion"
    private static let sshHostsKey = "serverhub.sshHosts.v1"

    /// 已知泄露凭证的 SHA256 (hex, 小写)。仅用于比对, 不含明文。
    private static let leakedSecretDigests: Set<String> = [
        "bf89a4653227067c7a5a7ccd40d770b55ae32cba1eb76d5b88cd6b52bcabc8b8"
    ]
    private static let leakedUserDigests: Set<String> = [
        "8c6976e5b5410415bde908bd4dee15dfb167a9c873fc4bb8a81f6f2ab448a918"
    ]
    /// 已知预置主机/名称的 SHA256 (初始服务器信息, 一并清除)
    private static let leakedHostDigests: Set<String> = [
        "5c5318833ed4aabcd5756b8303e8bcf1a26202426f64d6a289ad15228c6f81cc",
        "a7fc8ac134216763d3a8b29faacb7593c396b51d57dfca34a3022b1dc26d7f1a"
    ]
    private static let presetNameDigests: Set<String> = [
        "ad15a4570bea8be62cfd6f452765a6e905530f75504e319d1100db5d15a29f28"
    ]

    private static func digest(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8)))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func matches(_ value: String, _ digests: Set<String>) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && digests.contains(digest(value))
    }

    private static func isLeakedSecret(_ value: String) -> Bool { matches(value, leakedSecretDigests) }
    private static func isLeakedUsername(_ value: String) -> Bool { matches(value, leakedUserDigests) }
    private static func isLeakedHost(_ value: String) -> Bool { matches(value, leakedHostDigests) }
    private static func isPresetName(_ value: String) -> Bool { matches(value, presetNameDigests) }

    /// 幂等; 在 ConfigStore.load() / QBConfigStore.load() / SSHHostStore.init() 开头调用
    static func sanitizeIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        defaults.set(true, forKey: doneKey)

        sanitizeAppConfig(defaults)
        sanitizeLegacyConfig(defaults)
        sanitizeQBConfig(defaults)
        sanitizeSSHHosts(defaults)
    }

    // MARK: 多服务器配置

    private static func sanitizeAppConfig(_ defaults: UserDefaults) {
        guard let data = defaults.data(forKey: appConfigKey),
              var cfg = try? JSONDecoder().decode(AppConfig.self, from: data) else { return }
        var changed = false
        for i in cfg.servers.indices {
            if isPresetName(cfg.servers[i].name) {
                cfg.servers[i].name = "服务器 1"
                changed = true
            }
            if isLeakedHost(cfg.servers[i].host) {
                cfg.servers[i].host = ""
                changed = true
            }
            if isLeakedHost(cfg.servers[i].sshHost) {
                cfg.servers[i].sshHost = ""
                changed = true
            }
            if isLeakedSecret(cfg.servers[i].token) {
                cfg.servers[i].token = ""
                changed = true
            }
            if isLeakedSecret(cfg.servers[i].sshPassword) {
                cfg.servers[i].sshPassword = ""
                changed = true
            }
        }
        if changed, let d = try? JSONEncoder().encode(cfg) {
            defaults.set(d, forKey: appConfigKey)
        }
    }

    // MARK: 旧版单服务器配置 (legacy key)

    private static func sanitizeLegacyConfig(_ defaults: UserDefaults) {
        guard let data = defaults.data(forKey: legacyKey),
              var old = try? JSONDecoder().decode(ServerConfig.self, from: data) else { return }
        var changed = false
        if isPresetName(old.name) { old.name = "服务器 1"; changed = true }
        if isLeakedHost(old.host) { old.host = ""; changed = true }
        if isLeakedHost(old.sshHost) { old.sshHost = ""; changed = true }
        if isLeakedSecret(old.token) { old.token = ""; changed = true }
        if isLeakedSecret(old.sshPassword) { old.sshPassword = ""; changed = true }
        if changed, let d = try? JSONEncoder().encode(old) {
            defaults.set(d, forKey: legacyKey)
        }
    }

    // MARK: qBittorrent 配置 (命中任一已知预置值则整体清除, 需重新填写)

    private static func sanitizeQBConfig(_ defaults: UserDefaults) {
        guard let data = defaults.data(forKey: qbKey),
              let cfg = try? JSONDecoder().decode(QBConfig.self, from: data) else { return }
        if isLeakedUsername(cfg.username) || isLeakedSecret(cfg.password) || isLeakedHost(cfg.host) {
            defaults.removeObject(forKey: qbKey)
            defaults.set(3, forKey: qbVersionKey)  // 与 QBConfigStore.currentVersion 一致
        }
    }

    // MARK: SSH 主机档案 (预置主机的条目连私钥一起清除)

    private static func sanitizeSSHHosts(_ defaults: UserDefaults) {
        guard let data = defaults.data(forKey: sshHostsKey),
              var hosts = try? JSONDecoder().decode([SSHHostConfig].self, from: data) else { return }
        var changed = false
        for i in hosts.indices {
            if isLeakedSecret(hosts[i].password) {
                hosts[i].password = ""
                changed = true
            }
            if isLeakedHost(hosts[i].host) {
                // 该条目大概率由旧版预置服务器自动迁移而来, 凭证一并清除
                hosts[i].password = ""
                hosts[i].privateKey = ""
                changed = true
            }
        }
        if changed, let d = try? JSONEncoder().encode(hosts) {
            defaults.set(d, forKey: sshHostsKey)
        }
    }
}
