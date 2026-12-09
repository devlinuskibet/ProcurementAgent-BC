"""Company-scoped transport for BC280. Every lookup and mutation uses the caller's Windows token."""
import os
from pathlib import Path
from urllib.parse import urljoin, urlsplit
from uuid import UUID

import requests
from dotenv import load_dotenv
from requests_negotiate_sspi import HttpNegotiateAuth

load_dotenv(Path(__file__).with_name(".env"))


class BCError(Exception):
    """Retain BC's HTTP status so an optimistic concurrency conflict reaches the reviewer."""
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def literal(value):
    """Escape an OData string literal before requests percent-encodes the complete filter."""
    return "'" + str(value).replace("'", "''") + "'"


class BC:
    """Use a session per request/job. SSPI negotiates as the process user (normally LINUS\\LINZS)."""
    def __init__(self):
        self.server = os.environ["BC_SERVER"].rstrip("/")
        self.company = os.environ["BC_COMPANY_NAME"]
        self.session = requests.Session()
        self.session.trust_env = False
        self.session.auth = HttpNegotiateAuth()
        self.session.headers.update({"Accept": "application/json"})
        self._company = None

    def call(self, method, url, **kwargs):
        """Keep SSPI exchanges on the configured server, including paginated reads."""
        if urlsplit(url).netloc != urlsplit(self.server).netloc:
            raise BCError(502, "Unexpected BC continuation host")
        try:
            result = self.session.request(method, url, timeout=(5, 45), allow_redirects=False, **kwargs)
        except requests.RequestException as exc:
            raise BCError(503, f"BC280 connection failed: {exc}") from exc
        if not 200 <= result.status_code < 300:
            try:
                message = result.json()["error"]["message"]
            except (ValueError, KeyError, TypeError):
                message = result.reason
            raise BCError(result.status_code, str(message))
        return result.json() if result.content else {}

    def pages(self, url, params=None):
        """BC's server-driven paging must never silently omit the third vendor or an older receipt."""
        while url:
            response = self.call("GET", url, params=params)
            yield from response["value"]
            next_link = response.get("@odata.nextLink")
            url = urljoin(url, next_link) if next_link else None
            params = None

    def company_id(self):
        """Resolve the name in this BC instance. Recreated companies can have the same name and a different GUID."""
        if self._company is None:
            matches = [c for c in self.pages(self.server + "/api/v2.0/companies") if c["name"] == self.company]
            if len(matches) != 1:
                raise BCError(503, f"Expected one BC company named {self.company}")
            self._company = str(UUID(matches[0]["id"]))
        return self._company

    def url(self, entity, record=None):
        """SystemId routes avoid ambiguous composite purchase-line keys."""
        base = f"{self.server}/api/greencom/saccoProcure/v1.0/companies({self.company_id()})/{entity}"
        return base if record is None else f"{base}({UUID(str(record))})"

    def rows(self, entity, params=None):
        return list(self.pages(self.url(entity), params))

    def get(self, entity, record):
        return self.call("GET", self.url(entity, record))

    def create(self, entity, data):
        return self.call("POST", self.url(entity), json=data)

    def patch(self, entity, record, etag, data):
        """Use exactly the version read. A wildcard would let concurrent workers overwrite each other's decisions."""
        return self.call("PATCH", self.url(entity, record), json=data, headers={"If-Match": etag})

    def action(self, entity, record, name, etag, body=None):
        """Use BC's bound-action namespace and the precise reviewed version for the native transaction."""
        action = name[0].lower() + name[1:]
        return self.call("POST", self.url(entity, record) + "/Microsoft.NAV." + action,
                         json=body if body is not None else {}, headers={"If-Match": etag})

    # These tools expose live read-only evidence to each stage. The evaluator has no document-writing tool.
    def lookup_items(self):
        return self.rows("items")

    def lookup_vendors(self):
        return self.rows("vendors")

    def lookup_purchase_orders(self, number=None):
        return self.rows("purchaseOrders", {"$filter": "no eq " + literal(number)} if number else None)

    def lookup_purchase_lines(self, number):
        return self.rows("purchaseLines", {"$filter": "documentNo eq " + literal(number), "$orderby": "lineNo"})

    def lookup_purchase_invoices(self):
        return self.rows("purchaseInvoices")

    def related(self, stage, reference):
        """Compare against executed work only. A pending receipt cannot authorize an invoice."""
        return self.rows("procureTasks", {"$filter": f"stage eq '{stage}' and status eq 'Executed' and referenceNo eq {literal(reference)}"})

