import CGtk
import Foundation

extension MainWindow {
    /// The computers nearby, pairing with one, and whether this one may be used by others.
    func showPeers() {
        let peers = self.peers
        let nearby = Gtk.vertical(0), sharing = Gtk.vertical(0)
        var address = ""
        let entry = Gtk.entry("没有找到？输入 IP 地址", "") { address = $0.trimmingCharacters(in: .whitespaces) }
        adw_entry_row_set_show_apply_button(es_entry_row(entry), 1)
        Gtk.on(entry, "apply") { if !address.isEmpty { peers.pair(address: address) } }
        let content = Gtk.vertical(18, [
            Gtk.label("和另一台开着 Emulator Shell 的电脑配对，就能在这里新建、启动和操作它上面的模拟器。", "dim-label", wraps: true),
            nearby, Gtk.group("", [entry]), sharing,
        ])
        Gtk.margins(content, 20)
        let dialog = Gtk.dialog("其他电脑", width: 500, content)
        Gtk.follow(dialog) {
            Gtk.empty(nearby)
            gtk_box_append(es_box(nearby), Gtk.group("附近的电脑", peers.nearby.isEmpty
                ? [Gtk.row("正在查找…", subtitle: "请在另一台电脑上打开 Emulator Shell，并开启共享。", end: [adw_spinner_new()!])]
                : peers.nearby.map { peer in
                    Gtk.row(peer.name, subtitle: peer.addresses.joined(separator: "、"), end: [Gtk.button("配对", "suggested-action") { peers.pair(with: peer) }])
                }))
        }
        let row = Gtk.toggle("允许其他电脑使用这台电脑的模拟器", " ", peers.isShared) { peers.isShared = $0 }
        gtk_box_append(es_box(sharing), Gtk.group("", [row]))
        Gtk.follow(dialog) {
            adw_action_row_set_subtitle(es_action_row(row), peers.serverProblem ?? (!peers.isShared ? "关闭时，其他电脑找不到也连不上这台电脑。"
                : "其他电脑能找到“\(peers.computerName)”\(peers.serverPort.map { "（端口 \($0)）" } ?? "")，配对时要在这台电脑上允许。配对后，对方可以新建、启动和删除这里的模拟器。"))
        }
        let before = peers.lastPaired
        Gtk.follow(dialog) { [weak self] in
            // Paired from here: on to the computer's page.
            guard let paired = peers.lastPaired, paired != before else { return }
            self?.choice.tag = peers.links.first { $0.id == paired }?.tag
            adw_dialog_force_close(es_dialog(dialog))
        }
        Gtk.present(dialog, over: window)
    }
}
