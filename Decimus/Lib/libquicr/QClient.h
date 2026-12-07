// SPDX-FileCopyrightText: Copyright (c) 2023 Cisco Systems
// SPDX-License-Identifier: BSD-2-Clause

#ifndef QClient_h
#define QClient_h

#import "QClientCallbacks.h"

#include "quicr/session_callbacks.h"
#include "quicr/config.h"

#include <map>
#include <mutex>

class QClient final : public quicr::Session::ClientCallbacks
{
public:
    void OnStreamClosed(std::uint64_t stream_id, quicr::StreamClosedFlag flag) override;
    void StatusChanged(const std::shared_ptr<quicr::Session>& session, quicr::Session::Status status) override;
    quicr::Expected<void, quicr::Error<quicr::ErrorCode>> SetupReceived(
        const std::shared_ptr<quicr::Session>& session,
        const quicr::SetupAttributes& setupAttributes) override;
    void MetricsSampled(const std::shared_ptr<quicr::Session>& session,
                        const quicr::ConnectionMetrics& metrics) override;
    quicr::Reply<const quicr::PublishResponse, quicr::PublishErrorCode> PublishReceived(
        const std::shared_ptr<quicr::Session>& session,
        const quicr::RequestInfo& request,
        const quicr::PublishAttributes& attributes,
        std::weak_ptr<quicr::SubscribeNamespaceHandler> sub_ns_handler) override;


    void SetCallbacks(id<QClientCallbacks> callbacks);
    id<QClientCallbacks> GetCallbacks() const { return _callbacks; }
    void ResolvePublish(const quicr::RequestInfo& request,
                        const quicr::PublishOkAttributes& attributes,
                        std::shared_ptr<quicr::SubscribeTrackHandler> handler,
                        bool accepted);
    void CancelPendingPublishes();

private:
    using PublishReply = quicr::Reply<const quicr::PublishResponse, quicr::PublishErrorCode>;

    struct PendingPublish {
        std::weak_ptr<quicr::Session> session;
        quicr::PublishAttributes attributes;
        PublishReply::CompletionType completion;
    };

    __weak id<QClientCallbacks> _callbacks;
    std::mutex pending_publishes_mutex_;
    std::map<quicr::RequestInfo, PendingPublish> pending_publishes_;
};


#endif /* QClient_h */
