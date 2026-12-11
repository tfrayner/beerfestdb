import streamlit as st
import requests

def current_festival():
    uri = st.secrets.get("app", {}).get("current_festival_uri")
    # Disable SSL verification for local development; FIXME re-enable in production
    response = requests.get(uri, verify=False)
    festival = response.json()
    return festival["data"]["name"]
