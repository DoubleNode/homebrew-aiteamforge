#
#  sync_service.py
#  DoubleNode Dev-Team Infrastructure (AITeamForge)
#
#  Copyright (c) 2026 - 2025 DoubleNode.com. All rights reserved.
#

"""
Bidirectional Sync Service - Synchronizes kanban items with external tickets.

This service provides automatic synchronization between kanban items and
their linked external tickets (JIRA, Monday.com, GitHub, etc.) using the
IntegrationProvider interface.

Features:
- Iterate ticketLinks array to sync all linked tickets
- Per-link syncEnabled toggle
- Integration ID in all sync logging
- Multi-provider support via IntegrationProvider interface
- External-to-kanban sync: pulls ticket summary, status, type, and URL into
  the kanban link cache; maps external status to kanban status via
  configure_status_mapping()
- Kanban-to-external sync (outbound): pushes kanban title and status to the
  external ticket via provider.update_ticket(); status is only pushed when a
  reverse mapping exists (configure_status_mapping() required)
- Bidirectional sync: both directions in a single sync_ticket_link() call,
  with change-dict keys prefixed to avoid collisions (pushed_* vs inbound)
- Per-provider update support: JIRA (summary via PUT + status via
  transitions), Monday.com (summary + status via GraphQL mutations), GitHub
  Issues (summary -> title, status -> open/closed only)
"""

import logging
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Optional, List, Dict, Any, Callable
from enum import Enum

from .provider import IntegrationProvider, UpdateTicketResult, VerifyResult
from .manager import IntegrationManager, get_manager
from .ticket_links import (
    TicketLink,
    get_ticket_links,
    add_ticket_link,
    resolve_legacy_jira_integration,
)

# Configure logging with integration ID support
logger = logging.getLogger(__name__)


class SyncDirection(Enum):
    """Direction of synchronization."""
    EXTERNAL_TO_KANBAN = "external_to_kanban"  # External ticket -> Kanban item
    KANBAN_TO_EXTERNAL = "kanban_to_external"  # Kanban item -> External ticket
    BIDIRECTIONAL = "bidirectional"  # Both directions


class SyncStatus(Enum):
    """Result status of a sync operation."""
    SUCCESS = "success"
    SKIPPED = "skipped"  # Sync disabled for this link
    NO_CREDENTIALS = "no_credentials"
    NOT_FOUND = "not_found"
    ERROR = "error"
    NO_CHANGES = "no_changes"


@dataclass
class SyncResult:
    """Result of syncing a single ticket link."""
    integration_id: str
    ticket_id: str
    status: SyncStatus
    message: str
    changes: Dict[str, Any] = field(default_factory=dict)
    error: Optional[str] = None
    timestamp: str = field(default_factory=lambda: datetime.now(timezone.utc).isoformat())


@dataclass
class ItemSyncResult:
    """Result of syncing all ticket links for a kanban item."""
    item_id: str
    link_results: List[SyncResult] = field(default_factory=list)
    updated_item: Optional[Dict[str, Any]] = None

    @property
    def success_count(self) -> int:
        return sum(1 for r in self.link_results if r.status == SyncStatus.SUCCESS)

    @property
    def error_count(self) -> int:
        return sum(1 for r in self.link_results if r.status == SyncStatus.ERROR)

    @property
    def skipped_count(self) -> int:
        return sum(1 for r in self.link_results if r.status == SyncStatus.SKIPPED)


@dataclass
class TicketLinkConfig:
    """Extended TicketLink with sync configuration."""
    integration_id: str
    ticket_id: str
    sync_enabled: bool = True
    sync_direction: SyncDirection = SyncDirection.EXTERNAL_TO_KANBAN
    last_synced: Optional[str] = None
    sync_error: Optional[str] = None

    @classmethod
    def from_ticket_link(cls, link: TicketLink, link_data: Dict[str, Any]) -> 'TicketLinkConfig':
        """Create from TicketLink with additional sync config from raw data."""
        return cls(
            integration_id=link.integrationId,
            ticket_id=link.ticketId,
            sync_enabled=link_data.get('syncEnabled', True),
            sync_direction=SyncDirection(link_data.get('syncDirection', 'external_to_kanban')),
            last_synced=link_data.get('lastSynced'),
            sync_error=link_data.get('syncError')
        )


class SyncService:
    """
    Bidirectional synchronization service for kanban-ticket integration.

    Uses IntegrationProvider interface to support multiple ticket systems.
    Iterates through ticketLinks array and syncs each link individually.
    """

    def __init__(self, manager: Optional[IntegrationManager] = None):
        """
        Initialize the sync service.

        Args:
            manager: IntegrationManager instance. Uses global manager if None.
        """
        self.manager = manager or get_manager()
        self._status_mapping: Dict[str, Dict[str, str]] = {}  # integration_id -> {ext_status: kanban_status}

    def configure_status_mapping(
        self,
        integration_id: str,
        mapping: Dict[str, str]
    ) -> None:
        """
        Configure status mapping for an integration.

        Maps external ticket statuses to kanban statuses.

        Args:
            integration_id: The integration to configure
            mapping: Dict mapping external status -> kanban status

        Example:
            sync.configure_status_mapping('jira-example', {
                'To Do': 'backlog',
                'In Progress': 'in_progress',
                'Done': 'completed'
            })
        """
        self._status_mapping[integration_id] = mapping
        logger.info(
            f"[{integration_id}] Configured status mapping with {len(mapping)} entries"
        )

    def _get_kanban_status(
        self,
        integration_id: str,
        external_status: str
    ) -> Optional[str]:
        """Map external status to kanban status."""
        mapping = self._status_mapping.get(integration_id, {})
        return mapping.get(external_status)

    def _get_external_status(
        self,
        integration_id: str,
        kanban_status: str
    ) -> Optional[str]:
        """Map kanban status to external ticket status (inverse of _get_kanban_status).

        Inverts the forward mapping {ext_status: kanban_status} to produce
        {kanban_status: ext_status}.  The forward map may be non-injective
        (multiple external statuses map to the same kanban status); in that
        case we use the *first* key encountered in iteration order, which is
        insertion order under Python 3.7+.  Returns None when no mapping
        exists so callers can omit the field entirely rather than pushing a
        bad value.
        """
        forward = self._status_mapping.get(integration_id, {})
        for ext_status, kbn_status in forward.items():
            if kbn_status == kanban_status:
                return ext_status
        return None

    def _log_sync(
        self,
        integration_id: str,
        ticket_id: str,
        message: str,
        level: str = 'info'
    ) -> None:
        """Log with integration ID prefix for traceability."""
        log_message = f"[{integration_id}] [{ticket_id}] {message}"
        getattr(logger, level)(log_message)

    def sync_ticket_link(
        self,
        item: Dict[str, Any],
        link_data: Dict[str, Any],
        direction: SyncDirection = SyncDirection.EXTERNAL_TO_KANBAN
    ) -> SyncResult:
        """
        Sync a single ticket link.

        Executes the requested sync direction(s):
        - EXTERNAL_TO_KANBAN: fetches the external ticket via provider.verify()
          and updates the cached link fields (summary, status, ticketType, url)
          plus a mapped kanban status when configure_status_mapping() has been
          called for this integration.
        - KANBAN_TO_EXTERNAL: pushes the kanban item's title and status to the
          external ticket via provider.update_ticket().  Status is only pushed
          when a reverse mapping exists via configure_status_mapping(); fields
          are compared against the cached link values to avoid no-op writes.
        - BIDIRECTIONAL: both directions; change keys are prefixed to avoid
          collisions (``pushed_summary``/``pushed_status`` vs inbound keys).

        Note:
            ``provider.verify()`` is called unconditionally for *every*
            direction — including pure ``KANBAN_TO_EXTERNAL`` — to confirm the
            ticket still exists before any write. Callers should be aware that
            even an outbound-only sync incurs one read API call per link.

        Args:
            item: Kanban item dictionary
            link_data: Raw ticketLink dictionary from the item
            direction: Sync direction (default: EXTERNAL_TO_KANBAN)

        Returns:
            SyncResult with operation outcome
        """
        integration_id = link_data.get('integrationId', 'unknown')
        ticket_id = link_data.get('ticketId', 'unknown')

        # Check if sync is enabled for this link
        if not link_data.get('syncEnabled', True):
            self._log_sync(integration_id, ticket_id, "Sync disabled, skipping")
            return SyncResult(
                integration_id=integration_id,
                ticket_id=ticket_id,
                status=SyncStatus.SKIPPED,
                message="Sync disabled for this link"
            )

        # Get the provider
        provider = self.manager.get_provider(integration_id)
        if not provider:
            self._log_sync(integration_id, ticket_id, "Provider not found", 'warning')
            return SyncResult(
                integration_id=integration_id,
                ticket_id=ticket_id,
                status=SyncStatus.ERROR,
                message=f"Integration provider '{integration_id}' not found",
                error="provider_not_found"
            )

        if not provider.has_credentials():
            self._log_sync(integration_id, ticket_id, "No credentials configured", 'warning')
            return SyncResult(
                integration_id=integration_id,
                ticket_id=ticket_id,
                status=SyncStatus.NO_CREDENTIALS,
                message=f"Credentials not configured for {provider.name}"
            )

        # Verify/fetch ticket from external system
        self._log_sync(integration_id, ticket_id, "Fetching ticket status...")
        verify_result = provider.verify(ticket_id)

        if not verify_result.valid or not verify_result.exists:
            self._log_sync(integration_id, ticket_id, f"Ticket not found: {verify_result.error}", 'warning')
            return SyncResult(
                integration_id=integration_id,
                ticket_id=ticket_id,
                status=SyncStatus.NOT_FOUND,
                message=verify_result.error or "Ticket not found",
                error=verify_result.error
            )

        # Track changes
        changes = {}

        # Sync from external -> kanban
        if direction in (SyncDirection.EXTERNAL_TO_KANBAN, SyncDirection.BIDIRECTIONAL):
            changes.update(self._sync_external_to_kanban(
                item, link_data, verify_result, provider
            ))

        # Sync from kanban -> external
        if direction in (SyncDirection.KANBAN_TO_EXTERNAL, SyncDirection.BIDIRECTIONAL):
            changes.update(self._sync_kanban_to_external(item, link_data, provider))

        if changes:
            self._log_sync(integration_id, ticket_id, f"Synced: {changes}")
            return SyncResult(
                integration_id=integration_id,
                ticket_id=ticket_id,
                status=SyncStatus.SUCCESS,
                message="Sync completed",
                changes=changes
            )
        else:
            self._log_sync(integration_id, ticket_id, "No changes needed")
            return SyncResult(
                integration_id=integration_id,
                ticket_id=ticket_id,
                status=SyncStatus.NO_CHANGES,
                message="No changes needed"
            )

    def _sync_external_to_kanban(
        self,
        item: Dict[str, Any],
        link_data: Dict[str, Any],
        verify_result: VerifyResult,
        provider: IntegrationProvider
    ) -> Dict[str, Any]:
        """
        Sync data from external ticket to kanban item.

        Updates the ticketLink with latest external data.
        """
        integration_id = link_data.get('integrationId', '')
        changes = {}

        # Update cached ticket data in the link
        if verify_result.summary and link_data.get('summary') != verify_result.summary:
            link_data['summary'] = verify_result.summary
            changes['summary'] = verify_result.summary

        if verify_result.status and link_data.get('status') != verify_result.status:
            link_data['status'] = verify_result.status
            changes['external_status'] = verify_result.status

            # Map to kanban status if configured
            kanban_status = self._get_kanban_status(integration_id, verify_result.status)
            if kanban_status:
                changes['mapped_kanban_status'] = kanban_status

        if verify_result.ticket_type and link_data.get('ticketType') != verify_result.ticket_type:
            link_data['ticketType'] = verify_result.ticket_type
            changes['ticketType'] = verify_result.ticket_type

        if verify_result.url and link_data.get('ticketUrl') != verify_result.url:
            link_data['ticketUrl'] = verify_result.url
            changes['ticketUrl'] = verify_result.url

        # Update sync metadata
        link_data['lastSynced'] = datetime.now(timezone.utc).isoformat()
        link_data.pop('syncError', None)  # Clear any previous error

        return changes

    def _sync_kanban_to_external(
        self,
        item: Dict[str, Any],
        link_data: Dict[str, Any],
        provider: IntegrationProvider
    ) -> Dict[str, Any]:
        """
        Sync data from kanban item to the external ticket (outbound direction).

        Builds a minimal ``fields`` dict of values that differ from what is
        already cached in ``link_data`` so we avoid no-op writes.  Calls
        ``provider.update_ticket``, which never raises — failures are logged
        and surfaced via ``link_data['syncError']``.

        Change-dict keys are prefixed with ``pushed_`` to distinguish outbound
        changes from the inbound keys used by ``_sync_external_to_kanban``
        (``summary``, ``external_status``, ``mapped_kanban_status``, etc.).
        This makes it safe to call both directions and ``changes.update()``
        their results in ``sync_ticket_link`` without key collisions.

        Partial-failure handling: GitHub only supports open/closed, so a
        ``status`` push may be unsupported while the ``summary`` push succeeds.
        ``provider.update_ticket`` returns both outcomes in ``updated_fields``
        and/or ``error``; we update cache and change-keys for every field that
        *was* accepted, and record the error string in ``link_data['syncError']``
        for observability — but we do NOT treat a partial failure as a hard
        error that wipes the outbound changes dict.

        Cache-update contract: on success the local ``link_data`` cache is
        updated from the ``fields`` we *sent* (not from ``result.updated_fields``).
        This is safe only because every provider's ``update_ticket`` returns
        ``success=True`` exclusively after the external response confirms the
        change — i.e. ``success=True`` implies a confirmed write. Providers
        added in the future MUST honour this contract (confirm via the response
        body before returning success) or the cache may drift from reality.
        """
        integration_id = link_data.get('integrationId', '')
        ticket_id = link_data.get('ticketId', '')

        # --- Build fields dict: only include values that actually differ ---
        fields: Dict[str, Any] = {}

        # summary: kanban title -> external summary
        kanban_summary = item.get('title', item.get('summary', ''))
        if kanban_summary and kanban_summary != link_data.get('summary'):
            fields['summary'] = kanban_summary

        # status: reverse-map kanban status -> external status
        kanban_status = item.get('status', '')
        if kanban_status:
            external_status = self._get_external_status(integration_id, kanban_status)
            # Only push if we have a valid mapping AND it differs from cached external status
            if external_status and external_status != link_data.get('status'):
                fields['status'] = external_status

        if not fields:
            # Nothing to push; return empty to avoid an unnecessary API call
            return {}

        self._log_sync(integration_id, ticket_id, f"Pushing to external: {list(fields.keys())}")
        result: UpdateTicketResult = provider.update_ticket(ticket_id, fields)

        changes: Dict[str, Any] = {}

        if result.success:
            # Update the link cache to reflect what we pushed
            if 'summary' in fields:
                link_data['summary'] = fields['summary']
                changes['pushed_summary'] = fields['summary']

            if 'status' in fields:
                link_data['status'] = fields['status']
                changes['pushed_status'] = fields['status']

            link_data['lastSynced'] = datetime.now(timezone.utc).isoformat()
            link_data.pop('syncError', None)

        else:
            # Partial or full failure — log and cache the error, but still
            # capture any fields that were accepted (updated_fields may be
            # non-empty even when success=False, e.g. summary OK, status
            # unsupported on GitHub).
            accepted = result.updated_fields or {}

            if 'summary' in accepted:
                link_data['summary'] = accepted['summary']
                changes['pushed_summary'] = accepted['summary']

            if 'status' in accepted:
                link_data['status'] = accepted['status']
                changes['pushed_status'] = accepted['status']

            if accepted:
                link_data['lastSynced'] = datetime.now(timezone.utc).isoformat()

            # Record error for observability; does not prevent the accepted
            # fields from being returned as changes.
            error_msg = result.error or "update_ticket returned success=False"
            self._log_sync(
                integration_id, ticket_id,
                f"Push partial/failed: {error_msg}", 'warning'
            )
            link_data['syncError'] = error_msg

            if changes:
                changes['push_error'] = error_msg

        return changes

    def sync_item(
        self,
        item: Dict[str, Any],
        direction: SyncDirection = SyncDirection.EXTERNAL_TO_KANBAN
    ) -> ItemSyncResult:
        """
        Sync all ticket links for a kanban item.

        Iterates through the ticketLinks array and syncs each link.

        Args:
            item: Kanban item dictionary
            direction: Sync direction

        Returns:
            ItemSyncResult with all link sync results
        """
        item_id = item.get('id', item.get('itemId', 'unknown'))
        logger.info(f"[SYNC] Starting sync for item {item_id}")

        result = ItemSyncResult(item_id=item_id)

        # Get ticket links (handles both new array and legacy jiraId)
        ticket_links_data = item.get('ticketLinks', [])

        # Also check for legacy jiraId if no ticketLinks
        if not ticket_links_data:
            jira_id = item.get('jiraId') or item.get('jiraKey')
            if jira_id:
                # Create synthetic link data for legacy format
                # Integration resolved from config, never a hard-coded
                # client site (XACA-2014).
                legacy_integration_id, _ = resolve_legacy_jira_integration(
                    manager=self.manager
                )
                ticket_links_data = [{
                    'integrationId': legacy_integration_id,
                    'ticketId': jira_id,
                    'syncEnabled': True
                }]
                logger.info(f"[SYNC] [{item_id}] Using legacy jiraId: {jira_id}")

        if not ticket_links_data:
            logger.info(f"[SYNC] [{item_id}] No ticket links to sync")
            return result

        # Sync each link
        for link_data in ticket_links_data:
            try:
                link_result = self.sync_ticket_link(item, link_data, direction)
                result.link_results.append(link_result)
            except Exception as e:
                integration_id = link_data.get('integrationId', 'unknown')
                ticket_id = link_data.get('ticketId', 'unknown')
                logger.error(f"[{integration_id}] [{ticket_id}] Sync failed: {e}")
                result.link_results.append(SyncResult(
                    integration_id=integration_id,
                    ticket_id=ticket_id,
                    status=SyncStatus.ERROR,
                    message=str(e),
                    error=str(e)
                ))
                # Mark error on the link
                link_data['syncError'] = str(e)
                link_data['lastSynced'] = datetime.now(timezone.utc).isoformat()

        result.updated_item = item
        logger.info(
            f"[SYNC] [{item_id}] Complete: {result.success_count} success, "
            f"{result.error_count} errors, {result.skipped_count} skipped"
        )
        return result

    def sync_board(
        self,
        board_data: Dict[str, Any],
        direction: SyncDirection = SyncDirection.EXTERNAL_TO_KANBAN
    ) -> Dict[str, ItemSyncResult]:
        """
        Sync all items on a kanban board.

        Args:
            board_data: Full board JSON data
            direction: Sync direction

        Returns:
            Dict mapping item IDs to their sync results
        """
        results = {}

        # Collect all items from all columns
        columns = board_data.get('columns', [])
        for column in columns:
            items = column.get('items', [])
            for item in items:
                item_id = item.get('id', item.get('itemId'))
                if item_id:
                    results[item_id] = self.sync_item(item, direction)

        # Also check backlog if present
        backlog = board_data.get('backlog', {})
        backlog_items = backlog.get('items', [])
        for item in backlog_items:
            item_id = item.get('id', item.get('itemId'))
            if item_id:
                results[item_id] = self.sync_item(item, direction)

        logger.info(f"[SYNC] Board sync complete: {len(results)} items processed")
        return results


# Singleton instance
_sync_service: Optional[SyncService] = None


def get_sync_service() -> SyncService:
    """Get the global SyncService instance."""
    global _sync_service
    if _sync_service is None:
        _sync_service = SyncService()
    return _sync_service


def reset_sync_service() -> None:
    """Reset the singleton (for testing)."""
    global _sync_service
    _sync_service = None
