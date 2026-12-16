"""App Store Connect helper run from GitHub Actions (cloud sessions can't reach Apple directly).

Usage: python3 asc_fix.py <task> [args]
  status            print version, localizations, privacy URL, builds, review submissions
  ensure_version    create appStoreVersion for VERSION if missing and populate What's New
  whats_new         set whatsNew release notes on every localization of VERSION
  eula              append the Terms of Use (EULA) line to every description of the editable version
  attach <build>    attach build number <build> of that version to the editable version
  submit            submit the version for App Review
Env: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_FILE, VERSION (e.g. 1.2.1), BUNDLE_ID.
"""
import json, os, sys, time, urllib.request, urllib.error
import jwt

API = 'https://api.appstoreconnect.apple.com'
EULA = 'https://www.apple.com/legal/internet-services/itunes/dev/stdeula/'
EULA_LINE = 'Terms of Use (EULA): ' + EULA
PRIVACY = 'https://admin-pi-eosin-53.vercel.app/privacy.html'
VERSION = os.environ.get('VERSION', '1.2.1')
BUNDLE = os.environ.get('BUNDLE_ID', 'com.ocean.darrengalvin')

WHATS_NEW = (
    "Offline reliability update for deployed personnel:\n"
    "- Fixed Missions so all subscribed missions, daily tasks, affirmations, and milestones stay available offline\n"
    "- Added local on-device saving for Mission Planner, Checklists, Daily Brief, After Action Review, and Saved Tips\n"
    "- Bundled full offline starter content and fonts for instant launch without internet\n"
    "- Automatic background sync when returning to connectivity"
)


def token():
    key = open(os.environ['ASC_KEY_FILE']).read()
    now = int(time.time())
    return jwt.encode({'iss': os.environ['ASC_ISSUER_ID'], 'iat': now, 'exp': now + 1100,
                       'aud': 'appstoreconnect-v1'}, key, algorithm='ES256',
                      headers={'kid': os.environ['ASC_KEY_ID'], 'typ': 'JWT'})


def call(method, path, body=None, ok_fail=False):
    url = path if path.startswith('http') else API + path
    req = urllib.request.Request(url, method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={'Authorization': 'Bearer ' + token(),
                                          'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req) as r:
            d = r.read()
            return json.loads(d) if d else {}
    except urllib.error.HTTPError as e:
        msg = e.read().decode()
        print(f'!! {method} {path} -> {e.code}\n{msg}')
        if ok_fail:
            return None
        sys.exit(1)


def app_id():
    return call('GET', f'/v1/apps?filter[bundleId]={BUNDLE}')['data'][0]['id']


def version(aid, allow_missing=False):
    vs = call('GET', f'/v1/apps/{aid}/appStoreVersions?filter[platform]=IOS&filter[versionString]={VERSION}')['data']
    if not vs:
        if allow_missing:
            return None
        sys.exit(f'Version {VERSION} not found for app {aid}')
    return vs[0]


def ensure_version():
    aid = app_id()
    v = version(aid, allow_missing=True)
    if v is None:
        print(f'Creating new iOS appStoreVersion {VERSION}...')
        res = call('POST', '/v1/appStoreVersions', {
            'data': {
                'type': 'appStoreVersions',
                'attributes': {
                    'platform': 'IOS',
                    'versionString': VERSION,
                },
                'relationships': {
                    'app': {
                        'data': {'type': 'apps', 'id': aid},
                    },
                },
            },
        })
        v = res['data']
        print(f"Created version {VERSION} id={v['id']}")
        time.sleep(3)
    else:
        print(f"Version {VERSION} already exists: id={v['id']} state={v['attributes'].get('appStoreState')}")
    whats_new()


def whats_new():
    aid = app_id()
    v = version(aid)
    locs = call('GET', f"/v1/appStoreVersions/{v['id']}/appStoreVersionLocalizations?limit=50")['data']
    for loc in locs:
        lid = loc['id']
        locale = loc['attributes']['locale']
        call('PATCH', f'/v1/appStoreVersionLocalizations/{lid}', {
            'data': {
                'type': 'appStoreVersionLocalizations',
                'id': lid,
                'attributes': {
                    'whatsNew': WHATS_NEW,
                },
            },
        })
        print(f"{locale} whatsNew updated ({len(WHATS_NEW)} chars)")


def status():
    aid = app_id()
    v = version(aid, allow_missing=True)
    if v is None:
        print(f'app {aid} version {VERSION} does not exist yet')
        return
    a = v['attributes']
    print(f"app {aid} version {a['versionString']} id {v['id']} state {a.get('appStoreState')} / {a.get('appVersionState')}")
    b = call('GET', f"/v1/appStoreVersions/{v['id']}/build", ok_fail=True)
    if b and b.get('data'):
        print('attached build:', b['data']['attributes'].get('version'), b['data']['attributes'].get('processingState'))
    for loc in call('GET', f"/v1/appStoreVersions/{v['id']}/appStoreVersionLocalizations?limit=50")['data']:
        la = loc['attributes']
        d = la.get('description') or ''
        w = la.get('whatsNew') or ''
        print(f"\n--- {la['locale']} ({loc['id']}) has EULA link: {EULA in d}; whatsNew len: {len(w)}; supportUrl {la.get('supportUrl')}")
    for bd in call('GET', f'/v1/builds?filter[app]={aid}&filter[preReleaseVersion.version]={VERSION}&sort=-uploadedDate&limit=10')['data']:
        print('build', bd['attributes']['version'], bd['attributes']['processingState'], bd['id'])
    for s in call('GET', f'/v1/reviewSubmissions?filter[app]={aid}&filter[platform]=IOS&limit=10')['data']:
        print('reviewSubmission', s['id'], s['attributes'].get('state'), s['attributes'].get('submittedDate'))


def eula():
    aid = app_id()
    v = version(aid)
    for loc in call('GET', f"/v1/appStoreVersions/{v['id']}/appStoreVersionLocalizations?limit=50")['data']:
        d = (loc['attributes'].get('description') or '').rstrip()
        if EULA in d:
            print(loc['attributes']['locale'], 'already has the EULA link')
            continue
        new = d + '\n\n' + EULA_LINE + '\nPrivacy Policy: ' + PRIVACY
        if len(new) > 4000:
            sys.exit(f"{loc['attributes']['locale']}: description would exceed 4000 chars")
        call('PATCH', f"/v1/appStoreVersionLocalizations/{loc['id']}",
             {'data': {'type': 'appStoreVersionLocalizations', 'id': loc['id'], 'attributes': {'description': new}}})
        print(loc['attributes']['locale'], 'EULA link added')
    for info in call('GET', f'/v1/apps/{aid}/appInfos')['data']:
        for l in call('GET', f"/v1/appInfos/{info['id']}/appInfoLocalizations")['data']:
            if not l['attributes'].get('privacyPolicyUrl'):
                r = call('PATCH', f"/v1/appInfoLocalizations/{l['id']}",
                         {'data': {'type': 'appInfoLocalizations', 'id': l['id'], 'attributes': {'privacyPolicyUrl': PRIVACY}}}, ok_fail=True)
                print(l['attributes']['locale'], 'privacy URL set' if r else 'privacy URL could not be set')


def attach(build_number):
    aid = app_id()
    v = version(aid)
    for _ in range(60):
        bs = call('GET', f'/v1/builds?filter[app]={aid}&filter[preReleaseVersion.version]={VERSION}&filter[version]={build_number}')['data']
        if bs and bs[0]['attributes']['processingState'] == 'VALID':
            break
        print('build', build_number, bs[0]['attributes']['processingState'] if bs else 'not found yet', '- waiting')
        time.sleep(30)
    else:
        sys.exit('build never became VALID')
    b = bs[0]
    if b['attributes'].get('usesNonExemptEncryption') is None:
        call('PATCH', f"/v1/builds/{b['id']}", {'data': {'type': 'builds', 'id': b['id'], 'attributes': {'usesNonExemptEncryption': False}}}, ok_fail=True)
    call('PATCH', f"/v1/appStoreVersions/{v['id']}/relationships/build", {'data': {'type': 'builds', 'id': b['id']}})
    print('attached build', build_number)


def submit():
    aid = app_id()
    v = version(aid)
    subs = call('GET', f'/v1/reviewSubmissions?filter[app]={aid}&filter[platform]=IOS&filter[state]=UNRESOLVED_ISSUES,READY_FOR_REVIEW')['data']
    if subs:
        s = subs[0]
        print('using reviewSubmission', s['id'], s['attributes']['state'])
    else:
        s = call('POST', '/v1/reviewSubmissions', {'data': {'type': 'reviewSubmissions', 'attributes': {'platform': 'IOS'},
                 'relationships': {'app': {'data': {'type': 'apps', 'id': aid}}}}})['data']
        call('POST', '/v1/reviewSubmissionItems', {'data': {'type': 'reviewSubmissionItems', 'relationships': {
            'reviewSubmission': {'data': {'type': 'reviewSubmissions', 'id': s['id']}},
            'appStoreVersion': {'data': {'type': 'appStoreVersions', 'id': v['id']}}}}})
        print('created reviewSubmission', s['id'])
    items = call('GET', f"/v1/reviewSubmissions/{s['id']}/items", ok_fail=True)
    if items:
        for it in items['data']:
            print('item', it['id'], it['attributes'].get('state'))
    r = call('PATCH', f"/v1/reviewSubmissions/{s['id']}", {'data': {'type': 'reviewSubmissions', 'id': s['id'], 'attributes': {'submitted': True}}}, ok_fail=True)
    if r is None and s['attributes'].get('state') == 'UNRESOLVED_ISSUES':
        print('resubmitting the old submission failed; cancelling it and submitting a new one')
        call('PATCH', f"/v1/reviewSubmissions/{s['id']}", {'data': {'type': 'reviewSubmissions', 'id': s['id'], 'attributes': {'canceled': True}}})
        for _ in range(20):
            st = call('GET', f"/v1/reviewSubmissions/{s['id']}")['data']['attributes']['state']
            print('old submission state', st)
            if st in ('CANCELING',):
                time.sleep(15)
                continue
            break
        s = call('POST', '/v1/reviewSubmissions', {'data': {'type': 'reviewSubmissions', 'attributes': {'platform': 'IOS'},
                 'relationships': {'app': {'data': {'type': 'apps', 'id': aid}}}}})['data']
        call('POST', '/v1/reviewSubmissionItems', {'data': {'type': 'reviewSubmissionItems', 'relationships': {
            'reviewSubmission': {'data': {'type': 'reviewSubmissions', 'id': s['id']}},
            'appStoreVersion': {'data': {'type': 'appStoreVersions', 'id': v['id']}}}}})
        r = call('PATCH', f"/v1/reviewSubmissions/{s['id']}", {'data': {'type': 'reviewSubmissions', 'id': s['id'], 'attributes': {'submitted': True}}})
    elif r is None:
        sys.exit('submit failed')
    print('submitted, state now', r['data']['attributes'].get('state'))


if __name__ == '__main__':
    task = sys.argv[1]
    if task == 'attach':
        attach(sys.argv[2])
    else:
        {
            'status': status,
            'ensure_version': ensure_version,
            'whats_new': whats_new,
            'eula': eula,
            'submit': submit,
        }[task]()
