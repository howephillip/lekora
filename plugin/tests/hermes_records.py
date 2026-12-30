"""Hermes' conversation records for the tests that write them as Hermes does: its ``SessionDB`` up to 0.x,
and the same names over its storage interface from 1.0."""

from pathlib import Path

from lekora.hermes_store import Records, admissions, modern, open_records, records_of  # noqa: F401


class Writable(Records):
    def __init__(self, db_path=None, read_only=False):
        from hermes_constants import get_hermes_home
        opened = open_records(Path(db_path).parent if db_path else get_hermes_home(), read_only=read_only)
        super().__init__(opened._store, opened._release)

    def __getattr__(self, name):  # set_auto_title, get_title_source, …: by their own names
        if name.startswith("_"):
            raise AttributeError(name)
        return getattr(self._store.sessions, name)

    def get_session_title_source(self, session_id):
        source = self._store.sessions.get_title_source(session_id)
        return getattr(source, "value", source)

    def set_auto_title(self, session_id, title, source):
        from persistence.conversation.sessions import TitleSource
        return self._store.sessions.set_auto_title(session_id, title, source=TitleSource(source))

    def create_session(self, session_id, source, **more):
        from persistence.conversation.sessions import NewSession
        return self._store.sessions.create(NewSession(session_id=session_id, source=source, **more))

    @staticmethod
    def _message(message):
        from persistence.conversation.messages import NewMessage
        return NewMessage.from_live(message)

    def append_message(self, session_id, role, content=None, **more):
        return self._store.messages.append(session_id, self._message({"role": role, "content": content, **more}))

    def archive_and_compact(self, session_id, messages, tail_count=0):
        self._store.messages.compact(session_id, [self._message(m) for m in messages], carried_tail_count=tail_count)

    def publish_compression_child(self, parent_session_id, child_session_id, source, messages,
                                  require_compression_lease=True):
        from persistence.conversation.lineage import CompressionChild
        self._store.lineage.publish_compression_child(
            parent_session_id, CompressionChild(session_id=child_session_id, source=source),
            [self._message(m) for m in messages], require_compression_lease=require_compression_lease)

    def record_gateway_session_peer(self, session_id, **peer):
        self._store.routing.record_session_peer(session_id, **peer)

    def update_token_counts(self, session_id, *, input_tokens, output_tokens, model, estimated_cost_usd,
                            billing_provider):
        from persistence.conversation.usage import BillingRoute, TokenCounts, UsageDelta
        self._store.usage.queue_usage(session_id, UsageDelta(
            tokens=TokenCounts(input_tokens=input_tokens, output_tokens=output_tokens), api_call_count=1,
            estimated_cost_usd=estimated_cost_usd, route=BillingRoute(model=model, billing_provider=billing_provider)))

    def record_auxiliary_usage(self, session_id, task, *, input_tokens, output_tokens, **more):
        from persistence.conversation.usage import TokenCounts
        self._store.usage.record_auxiliary_usage(
            session_id, task, tokens=TokenCounts(input_tokens=input_tokens, output_tokens=output_tokens), **more)

    def flush_token_counts(self):
        assert self._store.usage.flush_usage()


if modern():
    SessionDB = Writable
else:
    from hermes_state import SessionDB  # noqa: F401
