-- This script implements a robust (but slow) forwarder in lua.
-- It aims is to forward each instance and delete it afterwards.
-- If it is interrupted, at startup, it will try to resend every instance currently stored in Orthanc.
-- When a job fails because of a network issue when forwarding, it will retry the job immediately.
-- it assumes that you have declared a 'destination' entry in the DicomWeb config.
--
-- Authentication to the destination can be done with:
--   - basic auth        (DESTINATION_USER / DESTINATION_PASSWORD)
--   - an api key        (DESTINATION_API_KEY)
--   - a client certificate (mutual TLS), alone or combined with one of the above:
--       DESTINATION_CERTIFICATE_FILE          (PEM, path inside the container)
--       DESTINATION_CERTIFICATE_KEY_FILE      (PEM, path inside the container)
--       DESTINATION_CERTIFICATE_KEY_PASSWORD  (optional, if the key is encrypted)
--     To trust a private CA for the destination's server certificate, use the standard
--     Orthanc option ORTHANC__HTTPS_CA_CERTIFICATES (HttpsVerifyPeers is true by default).
--
-- LIMITATION: the labeling feature relies on direct HTTP calls from lua (/tools/lookup and
-- /studies/{id}/labels/{label}) and Orthanc's lua HTTP primitives can't present a client certificate.
-- When a client certificate is configured, labeling is therefore disabled (a warning is logged).

function ForwardInstance(instanceId)
    local payload = {}
    payload["Resources"] = {}
    table.insert(payload["Resources"], instanceId)
    payload["Synchronous"] = false
    local job = ParseJson(RestApiPost("/dicom-web/servers/destination/stow", DumpJson(payload, true)))
    print("created job " .. job["ID"] .. " to transfer instance " .. instanceId)

    StoreKeyValue('jobs-ids-store', job["ID"], instanceId)
  
end
  
function IsSet(value)
    -- an env var that is not defined is nil, an env var defined as empty is ""
    return value ~= nil and value ~= ""
end

function FileIsReadable(path)
    local f = io.open(path, "r")
    if f == nil then
        return false
    end
    f:close()
    return true
end

function BuildDestinationConfig()
    -- builds the payload used to declare the 'destination' DicomWeb server in Orthanc
    local payload = {}
    payload["Url"] = urlDestination

    if IsSet(apiKey) then
        -- api key case
        payload["HttpHeaders"] = {["api-key"] = apiKey}
    elseif IsSet(userDestination) then
        -- user/password case
        payload["Username"] = userDestination
        payload["Password"] = passwordDestination
    end

    -- client certificate (mutual TLS), may be combined with the modes above
    if IsSet(certificateFile) or IsSet(certificateKeyFile) then
        if not (IsSet(certificateFile) and IsSet(certificateKeyFile)) then
            error("DESTINATION_CERTIFICATE_FILE and DESTINATION_CERTIFICATE_KEY_FILE must be provided together")
        end
        for _, path in ipairs({certificateFile, certificateKeyFile}) do
            if not FileIsReadable(path) then
                error("client certificate file not found or not readable: " .. path)
            end
        end

        payload["CertificateFile"] = certificateFile
        payload["CertificateKeyFile"] = certificateKeyFile
        if IsSet(certificateKeyPassword) then
            payload["CertificateKeyPassword"] = certificateKeyPassword
        end
    end

    return payload
end

function LabelingEnabled()
    -- labeling uses lua HTTP calls that can't use a client certificate
    return IsSet(labelToApply) and not IsSet(certificateFile)
end

  -- method called by Orthanc at startup
function Initialize()

    -- get the dicomweb destination params from the env var
    urlDestination = os.getenv("DESTINATION_URL")
    userDestination = os.getenv("DESTINATION_USER")
    passwordDestination = os.getenv("DESTINATION_PASSWORD")
    labelToApply = os.getenv("DESTINATION_LABEL")

    apiKey = os.getenv("DESTINATION_API_KEY")

    certificateFile = os.getenv("DESTINATION_CERTIFICATE_FILE")
    certificateKeyFile = os.getenv("DESTINATION_CERTIFICATE_KEY_FILE")
    certificateKeyPassword = os.getenv("DESTINATION_CERTIFICATE_KEY_PASSWORD")

    -- configure the dicomweb destination in Orthanc
    RestApiPut("/dicom-web/servers/destination",  DumpJson(BuildDestinationConfig(), true), false)

    if IsSet(labelToApply) and IsSet(certificateFile) then
        print("WARNING: DESTINATION_LABEL is ignored because a client certificate is configured " ..
              "(labeling is not supported with client certificate authentication)")
    end

    -- prepare urlDestination for calls to api
    urlDestination = string.gsub(urlDestination, "/dicom%-web", "")

    -- try to forward everything that is already in Orthanc at startup
    print("-------------- starting forwarder script")
    local allInstancesIds = ParseJson(RestApiGet("/instances"))
  
    for i, instanceId in pairs(allInstancesIds) do
        ForwardInstance(instanceId)
    end
  
    index = 1
    print("-------------- forwarder script started")
  
end
  
urlDestination = ""
userDestination = ""
passwordDestination = ""
labelToApply = ""
apiKey = ""
certificateFile = ""
certificateKeyFile = ""
certificateKeyPassword = ""

labeledStudyInstanceUIDs = {}
index = 1
tableSize = 10

function OnStoredInstance(instanceId, tags, metadata)
    -- everytime a new instance is received in Orthanc, forward it
    ForwardInstance(instanceId)

end
  
  
function OnJobFailure(jobId)
    print("job " .. jobId .. " failed")
  
    local job = ParseJson(RestApiGet("/jobs/" .. jobId))
    -- PrintRecursive(job)
  
    if job["Type"] == "DicomWebStowClient" then
  
        if job["Content"]["FunctionErrorCode"] == 9 then  -- 9 = Error in the network protocol
            -- retry
            RestApiPost("/jobs/" .. jobId .. "/resubmit", "")
  
        elseif job["Content"]["FunctionErrorCode"] == 7 then -- 7 = Accessing an inexistent item (bad dicom web server configuration)
            print("bad dicomweb configuration, no retry")

        elseif job["ErrorCode"] == -1 then -- internal error (e.g. if the instance has been deleted while the job was trying to execute)
            print("internal job error, no retry")
       
        else
            print("unhandled error code")
            PrintRecursive(job)
  
       end
    end
  
end

  
function OnJobSuccess(jobId)
  
    print("job " .. jobId .. " succeeded")
  
    -- the job ID could be out of the history (default value for JobsHistorySize is 10), especially if there is some parallelization
    local instanceId = GetKeyValue('jobs-ids-store', jobId)
  
    if instanceId ~= nil then
        print("instanceId " .. instanceId .. " found in kvs")
          
        if LabelingEnabled() then
            -- get studyInstanceUID (we do it here because the script should work when it starts with an already filled Orthanc)
            local studyInstanceUID = GetStudyInstanceUID(instanceId)
            
            -- check if studyInstanceUID has already been processed
            if not StudyAlreadyLabeled(studyInstanceUID) then

                -- get the remote Orthanc ID
                local orthancId = GetRemoteStudyId(studyInstanceUID)

                -- apply the label
                ApplyLabel(orthancId, labelToApply)

                -- mark it as labeled
                MarkStudyInstanceUIDAsLabeled(studyInstanceUID)
            end
        end

        -- delete instance once it has been transmitted to target
        RestApiDelete("/instances/" .. instanceId)

        DeleteKeyValue('jobs-ids-store', jobId)
    end
  
end

function GetStudyInstanceUID(instanceId)
    -- retrieve the Study instance UID based on the orthanc ID of a instance
    local seriesId = GetParentSeriesId(instanceId)
    local studyId = GetParentStudyId(seriesId)
    return ParseJson(RestApiGet("/studies/" .. studyId))["MainDicomTags"]["StudyInstanceUID"]
end

function GetParentSeriesId(instanceId)
   return ParseJson(RestApiGet("/instances/" .. instanceId))["ParentSeries"]
end

function GetParentStudyId(seriesId)
    return ParseJson(RestApiGet("/series/" .. seriesId))["ParentStudy"]
end

function StudyAlreadyLabeled(studyInstanceUID)
    -- returns true if the study has already been labeled
    -- (i.e the studyinstanceUID is in the table)
    for i,id in ipairs(labeledStudyInstanceUIDs) do
        if id == studyInstanceUID then
            -- already processed
            return true
        end
    end
    return false
end

function GetRemoteStudyId(studyInstanceUID)
    -- gets the orthanc study id from the destination Orthanc
    if IsSet(userDestination) then
        SetHttpCredentials(userDestination, passwordDestination)
    end
    SetHttpTimeout(1)

    local headers = {}
    if IsSet(apiKey) then
        -- api key case (api-key will take over the user/password if both are provided)
        headers = {["content-type"] = "application/json", ["api-key"] = apiKey}
    else
        headers = {["content-type"] = "application/json",}
    end
    local response = HttpPost(urlDestination .. "/tools/lookup", studyInstanceUID, headers)
    
    -- print(ParseJson(response)[1]["ID"])
    return ParseJson(response)[1]["ID"]
end

function ApplyLabel(orthancId, label)
    -- call the API route to apply the label to the study in the distant Orthanc
    if IsSet(userDestination) then
        SetHttpCredentials(userDestination, passwordDestination)
    end
    SetHttpTimeout(1)

    local headers = {}
    if IsSet(apiKey) then
        -- api key case (api-key will take over the user/password if both are provided)
        headers = {["api-key"] = apiKey,}
    else
        headers = nil
    end
    HttpPut(urlDestination .. "/studies/" .. orthancId .. "/labels/" .. label, "", headers)
end

function MarkStudyInstanceUIDAsLabeled(studyInstanceUID)
    -- insert the studyInstanceUID in the table,
    -- the table being a kind of circular buffer

    -- first filling of the table:
    if #labeledStudyInstanceUIDs ~= 10 then
        table.insert(labeledStudyInstanceUIDs, studyInstanceUID)
        index = #labeledStudyInstanceUIDs
    -- as soon as there are 10 elements, we have to recycle:
    else
        index = index + 1
        if index > 10 then
            index = 1
        end
        table.remove(labeledStudyInstanceUIDs, index)
        table.insert(labeledStudyInstanceUIDs, index, studyInstanceUID)
    end
end