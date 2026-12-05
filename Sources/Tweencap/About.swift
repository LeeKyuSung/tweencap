import AppKit

/// The About panel: version, license, where to get the source and updates, and third-party notices (Syphon's BSD
/// license asks for its notice to be reproduced in binary distributions). Keep in sync with THIRD_PARTY_NOTICES.md.
enum About {
    static let repository = URL(string: "https://github.com/LeeKyuSung/tweencap")!
    static let releases = URL(string: "https://github.com/LeeKyuSung/tweencap/releases")!

    static func show() {
        let body = NSMutableAttributedString()
        let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let bold = NSFont.boldSystemFont(ofSize: NSFont.smallSystemFontSize)
        func add(_ text: String, _ font: NSFont) {
            body.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
        }
        func link(_ text: String, _ url: URL) {
            body.append(NSAttributedString(string: text, attributes: [.font: small, .link: url]))
        }
        add(loc("Shows 30 fps capture as 60 fps with Apple's VideoToolbox frame interpolation.\n",
                "Apple VideoToolbox 프레임 보간으로 30fps 캡처 화면을 60fps로 보여 줍니다.\n"), small)
        add(loc("Free software under the GNU General Public License v3.0. Provided as is, without warranty.\n",
                "GNU GPL v3.0 자유 소프트웨어입니다. 있는 그대로 제공하며 보증하지 않습니다.\n"), small)
        add(loc("The license text is in Tweencap.app/Contents/Resources/LICENSE.txt.\n\n",
                "라이선스 전문은 Tweencap.app/Contents/Resources/LICENSE.txt에 있습니다.\n\n"), small)
        add(loc("Source code: ", "소스 코드: "), small)
        link(repository.absoluteString, repository)
        add(loc("\nNew versions: ", "\n새 판: "), small)
        link(releases.absoluteString, releases)
        add("\n\n", small)
        add("Syphon\n", bold)
        add(syphonLicense + "\n\n" + syphonMetalCopyright + "\n", small)
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Tweencap",
            .credits: body,
        ])
        NSApp.activate(ignoringOtherApps: true)
    }

    static let syphonLicense = """
    Syphon Framework License:

    Copyright 2010 bangnoise (Tom Butterworth) & vade (Anton Marini).
    All rights reserved.

    Redistribution and use in source and binary forms, with or without modification, are permitted provided that \
    the following conditions are met:

    * Redistributions of source code must retain the above copyright notice, this list of conditions and the \
    following disclaimer.

    * Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the \
    following disclaimer in the documentation and/or other materials provided with the distribution.

    * Neither the name of the Syphon Project nor the names of its contributors may be used to endorse or promote \
    products derived from this software without specific prior written permission.

    THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED \
    WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A \
    PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDERS BE LIABLE FOR ANY DIRECT, INDIRECT, \
    INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF \
    SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY \
    THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING \
    IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
    """

    /// Syphon's Metal server files carry their own copyright line under the same license
    static let syphonMetalCopyright = """
    Syphon Metal server files:
    Copyright 2020-2023 Maxime Touroute & Philippe Chaurand (www.millumin.com), bangnoise (Tom Butterworth) & vade \
    (Anton Marini). All rights reserved.
    """
}
