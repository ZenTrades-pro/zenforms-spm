import SwiftUI
internal import SwiftUIFlowLayout

struct FPFileAttachmentFieldCell: View {
    let displayName: String
    var fieldKey: String = ""
    let items: [String]
    var isViewOnly: Bool = false

    var onAttachFileClicked: (() -> Void)?
    var onItemsRemoved: ((Int)-> Void)?
    var onItemsClicked: ((String)-> Void)?

    @ViewBuilder
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                SwiftUI.Text(displayName)
                    .font(.headline)
                    .foregroundStyle(Color("ZT-Black"))

                Spacer()
                if !isViewOnly{
                    Button(FPLocalizationHelper.localize("lbl_Attach_file")) {
                        onAttachFileClicked?()
                    }
                    .foregroundColor(Color("BT-Primary"))
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .accessibilityIdentifier(fieldKey.isEmpty ? "" : FPFormAccessibilityIdentifiers.chooseAttachment(fieldKey))
                }
            }
            attachedFilesView
        }
        .padding(10)
        .background(Color.white)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(fieldKey.isEmpty ? "" : FPFormAccessibilityIdentifiers.field(fieldKey))
    }
    
    @ViewBuilder
    private var attachedFilesView: some View {
        FlowLayout(mode: .scrollable, items: items, itemSpacing: 4) { item in
            HStack(spacing: 8) {
                SwiftUI.Text(item)
                    .font(.footnote)
                    .fontWeight(.regular)
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                
                if !isViewOnly{
                    Button(action: {
                        if let index = items.firstIndex(of: item) {
                            onItemsRemoved?(index)
                        }
                    }) {
                        Image(systemName: "xmark")
                            .font(.body)
                            .foregroundColor(.white)
                            .padding(.trailing, 8)
                            .padding(.vertical, 4)
                    }
                }
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color("BT-Primary"))
            )
            .onTapGesture {
                onItemsClicked?(item)
            }
        }
    }
}

// MARK: - Preview
#Preview {
    FPFileAttachmentFieldCell(
        displayName: "Section Attachment",
        items: ["1059041.jpeg", "9667319.jpeg", "9833648.jpeg", "1907559.jpeg", "4457763.jpeg", "4644495.jpeg", "8198355.jpeg"],
        isViewOnly: false,
        onAttachFileClicked: {},
        onItemsRemoved: { _ in }
    )
}
