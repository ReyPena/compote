import SwiftUI

/// The Connected screen's Contacts section (PROTOCOL.md §8.10). Shown ONLY while the phone shares the
/// `contacts` capability (gated by the caller). A neutral-glass card with an "Open Contacts…" control
/// that presents the full searchable, alphabetically-sectioned browser; opening it requests the first
/// page. Purely a projection of the injected `ContactsModel` — it never stores contact truth.
struct ContactsPanel: View {
    let peerName: String
    /// Whether the live session can carry requests (only offer browsing while connected).
    let canOpen: Bool

    @Environment(ContactsModel.self) private var contacts
    @Environment(\.compoteSnapshotMode) private var snapshotMode
    @State private var showingContacts = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Contacts").font(.headline)
            HStack(spacing: 12) {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Browse \(peerName)'s contacts")
                        .font(.body.weight(.medium))
                    Text(canOpen ? "Search names, numbers, and emails · read-only"
                                 : "Reconnect to browse contacts")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                openButton
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 16))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $showingContacts) {
            ContactsView(peerName: peerName, onClose: { showingContacts = false })
                .environment(contacts)
                .frame(minWidth: 720, minHeight: 560)
        }
    }

    @ViewBuilder private var openButton: some View {
        // `.buttonStyle` needs a hosting window; the offscreen snapshot path draws a styled label.
        if snapshotMode {
            openLabel
        } else {
            Button {
                contacts.requestContacts()
                showingContacts = true
            } label: { openLabel }
                .buttonStyle(.plain)
                .disabled(!canOpen)
                .accessibilityLabel("Open \(peerName)'s contacts")
        }
    }

    private var openLabel: some View {
        Text("Open Contacts…")
            .font(.caption.weight(.semibold))
            .foregroundStyle(canOpen ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background((canOpen ? Color.accentColor : .gray).opacity(0.12), in: .capsule)
            .overlay(Capsule().strokeBorder((canOpen ? Color.accentColor : .gray).opacity(0.30)))
    }
}

/// The full Contacts browser: a two-column layout. Left: a search box over an alphabetically-sectioned
/// list (monogram/avatar, name, primary number/email; infinite scroll via `next_cursor`). Right: the
/// tapped contact's detail (all phones/emails/org, labeled). Read-only (no edit affordance). Neutral-
/// glass styling. Everything is held in memory only (never persisted).
struct ContactsView: View {
    let peerName: String
    var onClose: () -> Void = {}

    @Environment(ContactsModel.self) private var model
    @Environment(\.compoteSnapshotMode) private var snapshotMode
    @State private var searchText = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                listColumn
                    .frame(width: 300)
                Divider()
                detailColumn
                    .frame(maxWidth: .infinity)
            }
        }
        .background(Compote.Palette.pageBackground)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Header

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Contacts").font(.title2.weight(.semibold))
                Text("From \(peerName) · read-only").font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            closeButton
        }
        .padding(16)
    }

    @ViewBuilder private var closeButton: some View {
        if snapshotMode {
            Image(systemName: "xmark.circle.fill").font(.system(size: 22)).foregroundStyle(.secondary)
        } else {
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 22)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close contacts")
        }
    }

    // MARK: List (left)

    private var listColumn: some View {
        VStack(spacing: 0) {
            searchField
            Divider()
            Group {
                if snapshotMode {
                    VStack(spacing: 0) { listRows }
                } else {
                    ScrollView { VStack(spacing: 0) { listRows } }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    @ViewBuilder private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            if snapshotMode {
                Text(searchText.isEmpty ? "Search contacts" : searchText)
                    .foregroundStyle(searchText.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField("Search contacts", text: $searchText)
                    .textFieldStyle(.plain)
                    .onChange(of: searchText) { _, newValue in model.search(newValue) }
                    .accessibilityLabel("Search contacts")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.10)))
        .padding(12)
    }

    @ViewBuilder private var listRows: some View {
        ForEach(model.sections) { section in
            sectionHeader(section.key)
            ForEach(section.contacts) { contact in
                contactRow(contact)
                    .onAppear { model.requestNextIfNeeded(reaching: contact) }
                Divider().opacity(0.4)
            }
        }
        if model.isLoading {
            ProgressView().controlSize(.small).padding(12)
        } else if model.contacts.isEmpty {
            Text(model.query.isEmpty ? "No contacts" : "No matches")
                .font(.callout).foregroundStyle(.secondary).padding(20)
        }
    }

    private func sectionHeader(_ key: String) -> some View {
        Text(key)
            .font(.caption.weight(.bold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.vertical, 4)
            .background(.quaternary.opacity(0.25))
    }

    @ViewBuilder private func contactRow(_ contact: ContactRow) -> some View {
        let selected = model.openContactID == contact.id
        let content = HStack(spacing: 10) {
            avatar(contact, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(contact.title).font(.body.weight(.medium)).lineLimit(1)
                if !contact.primaryDetail.isEmpty {
                    Text(contact.primaryDetail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Color.accentColor.opacity(0.12) : .clear)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(contact.primaryDetail.isEmpty ? contact.title : "\(contact.title), \(contact.primaryDetail)")

        if snapshotMode {
            content
        } else {
            content.onTapGesture { model.openDetail(contact) }
        }
    }

    // MARK: Detail (right)

    @ViewBuilder private var detailColumn: some View {
        if let contact = model.detail {
            Group {
                if snapshotMode {
                    VStack(spacing: 0) { detailBody(contact) }
                } else {
                    ScrollView { detailBody(contact) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            emptyDetail
        }
    }

    private func detailBody(_ contact: ContactRow) -> some View {
        VStack(spacing: 16) {
            VStack(spacing: 10) {
                avatar(contact, size: 84)
                Text(contact.title).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                if !contact.org.isEmpty {
                    Text(contact.org).font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 24)

            if !contact.phones.isEmpty {
                fieldGroup(title: "Phone", icon: "phone.fill", fields: contact.phones)
            }
            if !contact.emails.isEmpty {
                fieldGroup(title: "Email", icon: "envelope.fill", fields: contact.emails)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private func fieldGroup(title: String, icon: String, fields: [ContactFieldRow]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption.weight(.bold)).foregroundStyle(.secondary)
            ForEach(fields) { field in
                HStack(spacing: 10) {
                    Image(systemName: icon).font(.caption).foregroundStyle(.tint).frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(field.value).font(.body).textSelection(.enabled)
                        if !field.label.isEmpty {
                            Text(field.label).font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var emptyDetail: some View {
        VStack(spacing: 10) {
            Image(systemName: "person.crop.circle")
                .font(.system(size: 34)).foregroundStyle(.tertiary)
            Text("Select a contact")
                .font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Avatar

    @ViewBuilder private func avatar(_ contact: ContactRow, size: CGFloat) -> some View {
        ZStack {
            if !contact.avatarThumb.isEmpty, let image = NSImage(data: contact.avatarThumb) {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Circle().fill(.quaternary.opacity(0.6))
                Text(contact.monogram)
                    .font(.system(size: size * 0.4, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}
