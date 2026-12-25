/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Network

extension NWListener {
    /// A listener for a test's own server, on a free port of `127.0.0.1` itself.
    ///
    /// A listener that is only limited to the loopback interface listens on every address of it. Another program on
    /// the Mac can then listen on `127.0.0.1` with the same port, if it shares ports (`SO_REUSEADDR`), and gets the
    /// test's requests. With the address taken, that program is refused.
    static func onLoopbackAddress(_ parameters: NWParameters = .tcp) throws -> NWListener {
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        return try NWListener(using: parameters)
    }
}
