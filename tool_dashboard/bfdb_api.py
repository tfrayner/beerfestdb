import streamlit as st
import requests

def current_festival():
    uri = st.secrets.get("app", {}).get("current_festival_uri")
    
    # Get the access token from the Streamlit user session
    access_token = st.user.tokens["access"]
    headers = {"Authorization": f"Bearer {access_token}"}
    
    # Disable SSL verification for local development; FIXME re-enable in production
    response = requests.get(uri, headers=headers, verify=False)
    festival = response.json()
    return festival["data"]["name"]
