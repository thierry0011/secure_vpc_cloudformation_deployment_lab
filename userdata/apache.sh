#!/bin/bash
# Reference copy of the User Data script run on WebServerA / WebServerB.
# The actual script CloudFormation executes is embedded inline in
# main.yaml, in the WebServerA/WebServerB UserData properties (as required:
# "Apache installed via User Data defined in CloudFormation"). This file is
# kept in the repo purely so the script is easy to read/review outside of
# the YAML.
#
# ${FullName} and ${LabName} are substituted by CloudFormation (Fn::Sub)
# at stack-creation time - they are not shell variables.

yum update -y
yum install -y httpd
systemctl enable httpd
systemctl start httpd

cat > /var/www/html/index.html << 'EOF'
<html>
  <head><title>${LabName}</title></head>
  <body>
    <h1>${FullName}</h1>
    <h2>${LabName}</h2>
  </body>
</html>
EOF
