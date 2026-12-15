#!/usr/bin/env bash
#
# find-spn.sh - work out the Kerberos SPN to use with MessQL for a SQL Server host, and print the
# ~/.mssqlpass line / --spn option to use.
#
# Use it when MessQL fails with:
#     The target principal name is incorrect.  Cannot generate SSPI context.
# See "Kerberos and SPNs" in the README for the background.
#
# What it does (read only, nothing is changed anywhere):
#   1. resolves the host through DNS: CNAMEs, addresses, and the reverse (PTR) names of those
#      addresses. These are the names the driver might build the SPN from
#   2. asks Active Directory (LDAP, using your Kerberos ticket) which of those names have an
#      MSSQLSvc SPN registered, and to which account
#   3. prints the SPN to use and a ready-to-paste ~/.mssqlpass line
#
# Needs: bash, host, ldapsearch (macOS has it; Linux: ldap-utils / openldap-clients) and a valid
# Kerberos ticket (`klist` to check, `kinit you@YOUR.REALM` to get one).

set -u

usage () {
	cat <<'EOF'
usage: find-spn.sh [options] <host>

  <host>              the server name you connect to, e.g. sql-alias.example.com
  -p, --port <port>   TCP port (default 1433)
  -d, --dbname <db>   database, only used to fill in the ~/.mssqlpass line
  -N, --alias <name>  alias, only used to fill in the ~/.mssqlpass line (default: first part of host)
  -D, --domain <dom>  AD domain to search, e.g. example.com (default: the host's domain)
  -S, --dc <host>     domain controller to query (default: found through DNS SRV records)
  --help, -?          this text
EOF
}

die () {
	echo "error: $*" >&2
	exit 1
}

HOST=""
PORT=1433
DB=""
ALIAS=""
DOMAIN=""
DC_OVERRIDE=""

while [ $# -gt 0 ]; do
	case "$1" in
		-p | --port) [ $# -ge 2 ] || die "$1 needs a value"; PORT=$2; shift 2 ;;
		-d | --dbname) [ $# -ge 2 ] || die "$1 needs a value"; DB=$2; shift 2 ;;
		-N | --alias) [ $# -ge 2 ] || die "$1 needs a value"; ALIAS=$2; shift 2 ;;
		-D | --domain) [ $# -ge 2 ] || die "$1 needs a value"; DOMAIN=$2; shift 2 ;;
		-S | --dc) [ $# -ge 2 ] || die "$1 needs a value"; DC_OVERRIDE=$2; shift 2 ;;
		--help | -\?) usage; exit 0 ;;
		-*) usage >&2; die "unknown option $1" ;;
		*) [ -z "$HOST" ] || die "only one host may be given"; HOST=$1; shift ;;
	esac
done

[ -n "$HOST" ] || { usage >&2; exit 1; }

# these values end up in an LDAP filter and a shell command, so keep them to plain host name characters
valid_name () {
	case "$1" in
		"" | *[!A-Za-z0-9._-]*) return 1 ;;
	esac
	return 0
}

valid_name "$HOST" || die "'$HOST' does not look like a host name"
case "$PORT" in
	"" | *[!0-9]*) die "port must be a number" ;;
esac

for tool in host ldapsearch klist; do
	command -v "$tool" > /dev/null 2>&1 || die "'$tool' is required but was not found"
done

lower () { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
strip_dot () { sed 's/\.$//'; }

# candidate host names, one per line, no duplicates (case insensitive)
CANDS=""
add_candidate () {
	local n
	n=$(printf '%s' "$1" | strip_dot)
	valid_name "$n" || return 0
	printf '%s\n' "$CANDS" | grep -iqxF -- "$n" && return 0
	CANDS="${CANDS:+$CANDS
}$n"
}

# ---------------------------------------------------------------- 1. DNS

echo "== 1. DNS: what does '$HOST' resolve to?"

hostout=$(host "$HOST" 2>&1) || {
	echo "$hostout" >&2
	die "could not resolve '$HOST'"
}

# host prints the fully qualified form of what you typed on the first line
FQDN=$(printf '%s\n' "$hostout" | awk 'NR==1{print $1}' | strip_dot)
valid_name "$FQDN" || FQDN=$HOST
add_candidate "$FQDN"

printf '%s\n' "$hostout" | sed 's/^/   /'

while IFS= read -r target; do
	[ -n "$target" ] && add_candidate "$target"
done <<EOF
$(printf '%s\n' "$hostout" | sed -n 's/.* is an alias for \(.*\)$/\1/p')
EOF

ADDRS=$(printf '%s\n' "$hostout" | awk '/ has address /{print $NF}' | sort -u)
[ -n "$ADDRS" ] || echo "   (no IPv4 address found, reverse names can't be checked)"

PTR_COUNT_MAX=0
PTR_NAMES=""
for ip in $ADDRS; do
	ptrout=$(host "$ip" 2>&1)
	ptrs=$(printf '%s\n' "$ptrout" | sed -n 's/.*domain name pointer \(.*\)$/\1/p')
	n=0
	for p in $ptrs; do
		add_candidate "$p"
		PTR_NAMES="${PTR_NAMES:+$PTR_NAMES
}$(printf '%s' "$p" | strip_dot)"
		n=$((n + 1))
	done
	[ "$n" -gt "$PTR_COUNT_MAX" ] && PTR_COUNT_MAX=$n
	echo "   reverse lookup of $ip: $n name(s)"
	for p in $ptrs; do echo "      $p" | strip_dot; done
done

echo
echo "   names the driver might build the SPN from:"
printf '%s\n' "$CANDS" | sed 's/^/      /'

# ---------------------------------------------------------------- 2. Active Directory

echo
echo "== 2. Active Directory: which of those names have an MSSQLSvc SPN?"

if [ -z "$DOMAIN" ]; then
	DOMAIN=${FQDN#*.}
	[ "$DOMAIN" = "$FQDN" ] && die "'$FQDN' has no domain part, pass one with -D"
fi
valid_name "$DOMAIN" || die "'$DOMAIN' does not look like a domain"

REALM=$(printf '%s' "$DOMAIN" | tr '[:lower:]' '[:upper:]')
BASE_DN="DC=$(printf '%s' "$DOMAIN" | sed 's/\./,DC=/g')"

if ! klist 2>&1 | grep -qi 'krbtgt'; then
	echo "   no Kerberos ticket found. get one with:  kinit <you>@$REALM" >&2
	exit 1
fi

if [ -n "$DC_OVERRIDE" ]; then
	valid_name "$DC_OVERRIDE" || die "'$DC_OVERRIDE' does not look like a host name"
	DCS=$DC_OVERRIDE
else
	# lowest priority first
	DCS=$(host -t SRV "_ldap._tcp.$DOMAIN" 2>/dev/null | awk '/has SRV record/{print $5, $8}' | sort -n | awk '{print $2}' | strip_dot | head -4)
	[ -n "$DCS" ] || die "no domain controllers found for $DOMAIN (SRV _ldap._tcp.$DOMAIN). pass one with -S"
fi

echo "   domain: $DOMAIN   search base: $BASE_DN"

# ldap_spns <host name>: lines "account<TAB>spn" for SPNs registered for that name, with or without a port
ldap_spns () {
	local name=$1 short out dc rc
	short=${name%%.*}
	for dc in $DCS; do
		out=$(ldapsearch -LLL -Q -Y GSSAPI -H "ldap://$dc" -b "$BASE_DN" -o ldif-wrap=no \
			"(servicePrincipalName=MSSQLSvc/${short}*)" sAMAccountName servicePrincipalName 2>&1)
		rc=$?
		if [ $rc -eq 0 ]; then
			# the prefix search is wide ("sql01*" also matches "sql010"), so keep only exact host matches
			printf '%s\n' "$out" | awk -v f="$(lower "$name")" -v s="$(lower "$short")" '
				/^sAMAccountName: / { acct = $2 }
				/^servicePrincipalName: / {
					spn = substr($0, length("servicePrincipalName: ") + 1)
					h = tolower(spn); sub(/^mssqlsvc\//, "", h); sub(/:.*/, "", h)
					if (h == f || h == s) printf "%s\t%s\n", acct, spn
				}'
			return 0
		fi
		LAST_LDAP_ERROR=$out
	done
	return 1
}

FOUND=""    # lines: candidate<TAB>account<TAB>spn
LDAP_FAILED=0
LAST_LDAP_ERROR=""

while IFS= read -r cand; do
	[ -n "$cand" ] || continue
	if res=$(ldap_spns "$cand"); then
		if [ -n "$res" ]; then
			echo "   $cand : registered"
			while IFS=$'\t' read -r acct spn; do
				echo "        $spn   (account $acct)"
				FOUND="${FOUND:+$FOUND
}$cand	$acct	$spn"
			done <<EOF
$res
EOF
		else
			echo "   $cand : no SPN"
		fi
	else
		LDAP_FAILED=1
		echo "   $cand : LDAP query failed"
	fi
done <<EOF
$CANDS
EOF

if [ "$LDAP_FAILED" -eq 1 ]; then
	echo >&2
	echo "the LDAP query failed on every domain controller tried (${DCS//$'\n'/, }). last error:" >&2
	printf '%s\n' "$LAST_LDAP_ERROR" | sed 's/^/   /' >&2
	exit 1
fi

# ---------------------------------------------------------------- 3. result

echo
echo "== 3. Result"

# the driver asks for MSSQLSvc/<fqdn>:<port>, so that's the form that has to exist
WANT=""
while IFS=$'\t' read -r cand acct spn; do
	[ -n "$spn" ] || continue
	if [ "$(lower "$spn")" = "$(lower "MSSQLSvc/$cand:$PORT")" ]; then
		WANT="$cand	$acct	$spn"
		break
	fi
done <<EOF
$FOUND
EOF

if [ -z "$WANT" ]; then
	if [ -n "$FOUND" ]; then
		echo "   SPNs exist for these names, but none in the MSSQLSvc/<host>:$PORT form the client asks for:"
		printf '%s\n' "$FOUND" | awk -F'\t' '{printf "      %s  (account %s)\n", $3, $2}'
		echo "   ask whoever runs AD to register MSSQLSvc/<host>:$PORT on the SQL Server service account."
	else
		echo "   none of the names has an MSSQLSvc SPN registered, so Kerberos can't work for this server."
		echo "   ask whoever runs AD to register one on the SQL Server service account, e.g."
		echo "      setspn -S MSSQLSvc/$FQDN:$PORT <sql service account>"
	fi
	exit 2
fi

WANT_CAND=$(printf '%s' "$WANT" | cut -f1)
WANT_ACCT=$(printf '%s' "$WANT" | cut -f2)
WANT_SPN=$(printf '%s' "$WANT" | cut -f3)

echo "   use SPN:  $WANT_SPN   (account $WANT_ACCT)"

ACCOUNTS=$(printf '%s\n' "$FOUND" | cut -f2 | sort -fu)
if [ "$(printf '%s\n' "$ACCOUNTS" | grep -c .)" -gt 1 ]; then
	echo
	echo "   note: more than one account owns an SPN for these names:"
	printf '%s\n' "$ACCOUNTS" | sed 's/^/      /'
	echo "   the SPN must belong to the account the SQL Server service runs as. check with your DBA."
fi

if [ "$(lower "$WANT_CAND")" != "$(lower "$FQDN")" ]; then
	echo
	echo "   note: that is the SPN of '$WANT_CAND', not of the name you typed ('$FQDN')."
	echo "   AD registers SPNs under the server's real name, so a CNAME alias has none of its own."
fi

if [ "$PTR_COUNT_MAX" -le 1 ] && [ "$(printf '%s\n' "$PTR_NAMES" | grep -c .)" -eq 1 ] \
	&& [ "$(lower "$PTR_NAMES")" = "$(lower "$WANT_CAND")" ]; then
	echo
	echo "   note: the address has a single reverse name and it has this SPN, so MessQL should already connect"
	echo "   without --spn. only add it if you still get the error."
fi

if [ "$PTR_COUNT_MAX" -gt 1 ]; then
	echo
	echo "   note: the address has $PTR_COUNT_MAX reverse (PTR) names. the driver may build its SPN from one that has"
	echo "   no SPN, which is the usual cause of this error. removing the stray PTR record fixes it for everyone."
fi

# ~/.mssqlpass: ':' separates fields so it is escaped as '\:' (and '\' as '\\')
ESCAPED_SPN=$(printf '%s' "$WANT_SPN" | sed 's/\\/\\\\/g; s/:/\\:/g')
[ -n "$ALIAS" ] || ALIAS=$(lower "${FQDN%%.*}")

echo
echo "   add to ~/.mssqlpass (integrated security: empty user and password):"
echo
echo "      $ALIAS:$FQDN:$PORT:$DB:::$ESCAPED_SPN"
echo
echo "   or one off on the command line:"
echo
echo "      messql -h $FQDN -p $PORT${DB:+ -d $DB} --spn $WANT_SPN"

# kvno (MIT Kerberos) can ask the KDC for a ticket for the SPN, the real test. macOS doesn't ship it
if command -v kvno > /dev/null 2>&1; then
	echo
	echo "== 4. Ticket test"
	if kvno "$WANT_SPN" 2>&1 | sed 's/^/   /'; then :; fi
fi
