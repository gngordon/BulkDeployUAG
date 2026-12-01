# BulkDeployUAG

PowerShell script to bulk deploy or redeploy Omnissa Unified Access Gateway (UAG) appliances.
This allows the selection of multiple UAGs. For each selected, it generates a runtime version of the deployment INI files to use the with the desired installation OVA. It optionally updates the target string to use the supplied credentials, and then deploys the UAG.
This will deploy multiple UAGs concurrently, the number of which can be controlled by the Settings.ini file.
This launches a web browser GUI.

Currently this has only been tested with deployments to VMware vCenter and vSphere environments.

* Choose which directory contains your UAG INI files (if not in default)
* Select the Unified Access Gateway installation OVA image to use.
* Optionally define different target credentials to use to authenticate to install.
* Choose which Unified Access Gateways to deploy from a list generated from the ini files in the chosen directory.
* Review logs.

## Usage
* .\BulkDeployUAG.ps1
* .\BulkDeployUAG.ps1 [port] - uses the specified port for the the Web UI.

## Requirements
* UAG ini files available in either the folder you specify in settings.ini, or in a folder you will select when using the script. The default is a subfolder called ini.
* Unified Access Gateway installation OVA
* uagdeploy PowerShell scripts, available with the Unified Access Gateway download (uagdeploy.ps1, uagdeploy.psm1, etc.), This should be extracted into a subfolder called uagdeploy, or into a location you specify in settings.ini.
* VMware ovftool installed
* Edit the settings.ini file and customize entries to match your environment and requirements. This can also be done using the Settings button in the GUI