#
#  ticket_links.py
#  DoubleNode Dev-Team Infrastructure (AITeamForge)
#
#  Copyright (c) 2026 - 2025 DoubleNode.com. All rights reserved.
#

"""
ticketLinks Data Model Helpers

Provides utility functions for managing the ticketLinks array on kanban items.
Replaces the single jiraId field with a flexible array of ticket links.
"""

from dataclasses import dataclass, field, asdict
from datetime import datetime, timezone
from typing import Optional, List, Dict, Any, Tuple


# Generic integration ID recorded on links built from a legacy jiraId/jiraKey/
# jira field when NO Jira integration is configured. A legacy field carries no
# information about which Jira site it belongs to, so the link gets this
# neutral ID and no ticketUrl rather than a hard-coded site URL (XACA-2014).
LEGACY_JIRA_INTEGRATION_ID = 'jira'


@dataclass
class TicketLink:
    """A link between a kanban item and an external ticket."""
    integrationId: str
    ticketId: str
    ticketUrl: Optional[str] = None
    summary: Optional[str] = None
    status: Optional[str] = None
    ticketType: Optional[str] = None
    linkedAt: Optional[str] = None
    linkedBy: Optional[str] = None

    def __post_init__(self):
        if not self.linkedAt:
            self.linkedAt = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    @classmethod
    def from_dict(cls, data: Dict[str, Any]) -> 'TicketLink':
        """Create TicketLink from dictionary."""
        return cls(
            integrationId=data.get('integrationId', ''),
            ticketId=data.get('ticketId', ''),
            ticketUrl=data.get('ticketUrl'),
            summary=data.get('summary'),
            status=data.get('status'),
            ticketType=data.get('ticketType') or data.get('type'),
            linkedAt=data.get('linkedAt'),
            linkedBy=data.get('linkedBy')
        )

    def to_dict(self) -> Dict[str, Any]:
        """Convert to dictionary, excluding None values."""
        result = asdict(self)
        return {k: v for k, v in result.items() if v is not None}


def resolve_legacy_jira_integration(
    integration_id: Optional[str] = None,
    manager: Any = None
) -> Tuple[str, Any]:
    """
    Resolve which integration a legacy jiraId/jiraKey/jira field belongs to.

    Resolution order:
      1. ``integration_id`` if the caller passes one (its provider is looked
         up so the ticket URL can be built; it may legitimately be absent).
      2. The FIRST enabled ``type: "jira"`` integration in the integrations
         config (``config/integrations.json`` or the team override).
      3. ``LEGACY_JIRA_INTEGRATION_ID`` with no provider (so no ticketUrl).

    There is deliberately no hard-coded Jira site: the base URL always comes
    from configuration.

    Args:
        integration_id: Explicit integration ID to use, if known.
        manager: IntegrationManager to query. Uses the global manager if None.

    Returns:
        Tuple of (integration_id, provider_or_None).
    """
    try:
        if manager is None:
            from .manager import get_manager
            manager = get_manager()
        if integration_id:
            return integration_id, manager.get_provider(integration_id)
        providers = manager.get_providers_by_type('jira')
        if providers:
            return providers[0].id, providers[0]
    except Exception:
        # Config unreadable / package imported standalone: fall through to
        # the neutral default rather than failing a read path.
        pass
    return integration_id or LEGACY_JIRA_INTEGRATION_ID, None


def build_legacy_jira_link(
    jira_id: str,
    integration_id: Optional[str] = None,
    manager: Any = None
) -> TicketLink:
    """
    Build a TicketLink for a legacy jiraId value.

    The integration and browse URL come from the integrations config via
    resolve_legacy_jira_integration(); ticketUrl is None when no configured
    provider can build one.
    """
    resolved_id, provider = resolve_legacy_jira_integration(integration_id, manager)
    ticket_url = None
    if provider is not None:
        try:
            ticket_url = provider.get_ticket_url(jira_id) or None
        except Exception:
            ticket_url = None
    return TicketLink(
        integrationId=resolved_id,
        ticketId=jira_id,
        ticketUrl=ticket_url
    )


def get_ticket_links(item: Dict[str, Any]) -> List[TicketLink]:
    """
    Get all ticket links from a kanban item.

    Handles both new ticketLinks array and legacy jiraId field.

    Args:
        item: Kanban item dictionary

    Returns:
        List of TicketLink objects
    """
    links = []

    # Check for new ticketLinks array
    if 'ticketLinks' in item and isinstance(item['ticketLinks'], list):
        for link_data in item['ticketLinks']:
            links.append(TicketLink.from_dict(link_data))

    # Check for legacy jiraId (backward compatibility)
    elif 'jiraId' in item or 'jiraKey' in item or 'jira' in item:
        jira_id = item.get('jiraId') or item.get('jiraKey') or item.get('jira')
        if jira_id:
            links.append(build_legacy_jira_link(jira_id))

    return links


def add_ticket_link(item: Dict[str, Any], link: TicketLink) -> Dict[str, Any]:
    """
    Add a ticket link to a kanban item.

    Initializes ticketLinks array if needed. Prevents duplicates.

    Args:
        item: Kanban item dictionary
        link: TicketLink to add

    Returns:
        Updated item dictionary
    """
    if 'ticketLinks' not in item:
        item['ticketLinks'] = []

    # Check for duplicate (same integration + ticketId)
    for existing in item['ticketLinks']:
        if (existing.get('integrationId') == link.integrationId and
            existing.get('ticketId') == link.ticketId):
            # Update existing link instead of adding duplicate
            existing.update(link.to_dict())
            return item

    # Add new link
    item['ticketLinks'].append(link.to_dict())
    return item


def remove_ticket_link(
    item: Dict[str, Any],
    integration_id: str,
    ticket_id: str
) -> Dict[str, Any]:
    """
    Remove a specific ticket link from a kanban item.

    Args:
        item: Kanban item dictionary
        integration_id: Integration ID to match
        ticket_id: Ticket ID to match

    Returns:
        Updated item dictionary
    """
    if 'ticketLinks' not in item:
        return item

    item['ticketLinks'] = [
        link for link in item['ticketLinks']
        if not (link.get('integrationId') == integration_id and
                link.get('ticketId') == ticket_id)
    ]

    return item


def clear_ticket_links(item: Dict[str, Any]) -> Dict[str, Any]:
    """
    Remove all ticket links from a kanban item.

    Args:
        item: Kanban item dictionary

    Returns:
        Updated item dictionary with empty ticketLinks
    """
    item['ticketLinks'] = []
    return item


def get_primary_ticket_link(item: Dict[str, Any]) -> Optional[TicketLink]:
    """
    Get the primary (first) ticket link from an item.

    Useful for backward compatibility when only one link is expected.

    Args:
        item: Kanban item dictionary

    Returns:
        First TicketLink or None
    """
    links = get_ticket_links(item)
    return links[0] if links else None


def has_ticket_link(
    item: Dict[str, Any],
    integration_id: Optional[str] = None,
    ticket_id: Optional[str] = None
) -> bool:
    """
    Check if an item has any ticket links, optionally filtering.

    Args:
        item: Kanban item dictionary
        integration_id: Optional integration ID to filter by
        ticket_id: Optional ticket ID to filter by

    Returns:
        True if matching link(s) exist
    """
    links = get_ticket_links(item)

    if not links:
        return False

    if integration_id is None and ticket_id is None:
        return True

    for link in links:
        if integration_id and link.integrationId != integration_id:
            continue
        if ticket_id and link.ticketId != ticket_id:
            continue
        return True

    return False


def migrate_jira_id_to_ticket_links(
    item: Dict[str, Any],
    default_integration_id: Optional[str] = None,
    preserve_legacy: bool = True,
    manager: Any = None
) -> Dict[str, Any]:
    """
    Migrate legacy jiraId field to new ticketLinks array.

    Args:
        item: Kanban item dictionary
        default_integration_id: Integration ID to use for migrated links.
            If None, the first enabled Jira integration in the integrations
            config is used, else LEGACY_JIRA_INTEGRATION_ID (see
            resolve_legacy_jira_integration()).
        preserve_legacy: If True, keep original jiraId field
        manager: IntegrationManager used to resolve the integration and its
            browse URL. Uses the global manager if None.

    Returns:
        Updated item dictionary
    """
    jira_id = item.get('jiraId') or item.get('jiraKey') or item.get('jira')

    if not jira_id:
        return item

    # Initialize ticketLinks if needed
    if 'ticketLinks' not in item:
        item['ticketLinks'] = []

    # Create link from legacy field (integration + URL resolved from config)
    link = build_legacy_jira_link(jira_id, default_integration_id, manager)

    # Check if already migrated
    for existing in item['ticketLinks']:
        if (existing.get('integrationId') == link.integrationId and
            existing.get('ticketId') == jira_id):
            # Already migrated
            return item

    item['ticketLinks'].append(link.to_dict())

    # Optionally remove legacy fields
    if not preserve_legacy:
        item.pop('jiraId', None)
        item.pop('jiraKey', None)
        item.pop('jira', None)

    return item


def get_ticket_links_summary(item: Dict[str, Any]) -> str:
    """
    Get a summary string of all ticket links.

    Useful for display purposes.

    Args:
        item: Kanban item dictionary

    Returns:
        Comma-separated list of ticket IDs
    """
    links = get_ticket_links(item)
    if not links:
        return ""

    return ", ".join(link.ticketId for link in links)
