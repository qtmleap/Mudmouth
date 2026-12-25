//
//  ChannelPipeline+HTTPServerCodec.swift
//  MudmouthHTTPHooks
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import NIOCore
import NIOHTTP1

package extension ChannelPipeline.SynchronousOperations {
    /// Adds the HTTP codec that `HTTPHookHandler` must directly follow.
    ///
    /// Only NIO's own setup tells the response encoder the method of every request it decodes. Without it, a response to
    /// `HEAD` that has no length is ended with an empty chunk, which the client reads as the start of the next response.
    ///
    /// The options stay off: `HTTPHookHandler` orders pipelined requests itself and refuses upgrades, and what the server
    /// sent is forwarded as it is. The decoder drops what follows a refused `CONNECT` or upgrade instead of forwarding it.
    func addHookedHTTPServerCodec() throws {
        try configureHTTPServerPipeline(
            withPipeliningAssistance: false, withErrorHandling: false, withOutboundHeaderValidation: false,
        )
    }
}
