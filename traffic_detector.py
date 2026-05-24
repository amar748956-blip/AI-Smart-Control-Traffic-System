import cv2
from ultralytics import YOLO
import firebase_admin
from firebase_admin import credentials, db
import os
import threading
import time

# --- 1. SETUP FIREBASE ---
if os.path.exists("serviceAccountKey.json"):
    cred = credentials.Certificate("serviceAccountKey.json")
    if not firebase_admin._apps:
        firebase_admin.initialize_app(cred, {
            'databaseURL': 'https://traffic-detector-a07a0-default-rtdb.firebaseio.com/' 
        })
    print("Firebase Connected!")
else:
    print("ERROR: serviceAccountKey.json not found!")

# --- 2. GLOBAL DATA & LOGIC ---
camera_counts = {"Webcam": 0, "Hotspot_Phone": 0, "Client_Phone": 0}
model_lock = threading.Lock() 

def calculate_dashboard_logic(counts):
    """Determines which traffic light should be GREEN based on the highest count."""
    total = sum(counts.values())
    if total == 0:
        return {"green_light": "None", "timer": 30, "msg": "No Traffic"}
    
    # Find the camera with the highest count
    green_camera = max(counts, key=counts.get)
    return {"green_light": green_camera, "timer": 60, "msg": f"{green_camera} has most traffic"}

def sync_to_firebase():
    try:
        logic = calculate_dashboard_logic(camera_counts)
        
        # Original push
        db.reference('traffic_dashboard').set({
            "total_detected": sum(camera_counts.values()),
            "green_light_for": logic['green_light'],
            "timer_seconds": logic['timer'],
            "system_message": logic['msg'],
            "camera_counts": camera_counts.copy(),
            "last_sync": time.strftime("%H:%M:%S")
        })
        
        # Push to traffic_status so main.dart gets the update
        db.reference('traffic_status').set({
            "count": sum(camera_counts.values()),
            "status": f"Green Signal: {logic['green_light']} (Timer: {logic['timer']}s)"
        })
    except Exception as e:
        print(f"Sync Error: {e}")

# --- 3. CAMERA WORKER ---
model = YOLO('yolov8n.pt') 

def start_camera(name, source):
    cap = cv2.VideoCapture(source)
    
    # Try to force a clear resolution for better detection
    cap.set(cv2.CAP_PROP_FRAME_WIDTH, 640)
    cap.set(cv2.CAP_PROP_FRAME_HEIGHT, 480)

    while True:
        success, frame = cap.read()
        if not success:
            continue

        with model_lock:
            # Lowered conf to 0.60 so your laptop webcam can 'see' you better
            results = model.track(frame, classes=[0, 2, 5, 7], conf=0.60, persist=True, verbose=False)
        
        if results[0].boxes:
            camera_counts[name] = len(results[0].boxes)
            threading.Thread(target=sync_to_firebase).start()
        else:
            camera_counts[name] = 0

        # UI Overlay
        annotated_frame = results[0].plot()
        cv2.putText(annotated_frame, f"{name} Count: {camera_counts[name]}", 
                    (20, 60), cv2.FONT_HERSHEY_SIMPLEX, 1.0, (0, 255, 0), 2)

        cv2.imshow(name, annotated_frame)
        if cv2.waitKey(1) & 0xFF == ord("q"): break

    cap.release()

# --- 4. RUN ---
sources = {
    "Webcam": 0,
    "Hotspot_Phone": "http://192.168.43.1:4747/video",   # Phone sharing hotspot
    "Client_Phone": "http://192.168.43.117:4747/video"   # Phone connected via WiFi
}

print("Starting AI Dashboard... Adjusted to 60% Confidence.")

threads = []
for cam_name, cam_source in sources.items():
    time.sleep(2)
    t = threading.Thread(target=start_camera, args=(cam_name, cam_source))
    t.daemon = True
    t.start()
    threads.append(t)

try:
    while True: time.sleep(1)
except KeyboardInterrupt:
    print("Exiting...")
finally:
    cv2.destroyAllWindows()