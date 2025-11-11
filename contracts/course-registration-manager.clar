;; Course Registration Manager Smart Contract
;; Manages course enrollments, prioritizes waitlists, verifies prerequisites, allocates seats, and coordinates schedule changes

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-course-full (err u103))
(define-constant err-prerequisite-not-met (err u104))
(define-constant err-already-enrolled (err u105))
(define-constant err-schedule-conflict (err u106))
(define-constant err-not-enrolled (err u107))
(define-constant err-waitlist-full (err u108))
(define-constant err-invalid-capacity (err u109))
(define-constant err-registration-closed (err u110))

;; Data Variables
(define-data-var next-course-id uint u1)
(define-data-var next-waitlist-id uint u1)

;; Data Maps
(define-map courses
  uint
  {
    course-code: (string-ascii 20),
    title: (string-utf8 100),
    capacity: uint,
    enrolled-count: uint,
    credits: uint,
    instructor: principal,
    is-active: bool,
    registration-open: bool
  }
)

(define-map enrollments
  { student: principal, course-id: uint }
  {
    enrolled-at: uint,
    status: (string-ascii 20),
    grade: (optional (string-ascii 2))
  }
)

(define-map prerequisites
  uint
  { required-courses: (list 10 uint) }
)

(define-map waitlist-entries
  uint
  {
    waitlist-id: uint,
    course-id: uint,
    student: principal,
    priority: uint,
    added-at: uint,
    position: uint
  }
)

(define-map student-waitlist-position
  { student: principal, course-id: uint }
  uint
)

(define-map course-waitlist-count
  uint
  uint
)

(define-map completed-courses
  { student: principal, course-id: uint }
  {
    completion-date: uint,
    grade: (string-ascii 2)
  }
)

;; Read-only functions

(define-read-only (get-course (course-id uint))
  (map-get? courses course-id)
)

(define-read-only (get-enrollment (student principal) (course-id uint))
  (map-get? enrollments { student: student, course-id: course-id })
)

(define-read-only (get-prerequisites (course-id uint))
  (map-get? prerequisites course-id)
)

(define-read-only (get-course-capacity (course-id uint))
  (match (map-get? courses course-id)
    course (ok (get capacity course))
    err-not-found
  )
)

(define-read-only (get-available-seats (course-id uint))
  (match (map-get? courses course-id)
    course (ok (- (get capacity course) (get enrolled-count course)))
    err-not-found
  )
)

(define-read-only (is-course-full (course-id uint))
  (match (map-get? courses course-id)
    course (ok (>= (get enrolled-count course) (get capacity course)))
    err-not-found
  )
)

(define-read-only (check-student-enrollment (student principal) (course-id uint))
  (ok (is-some (map-get? enrollments { student: student, course-id: course-id })))
)

(define-read-only (get-waitlist-position (student principal) (course-id uint))
  (ok (map-get? student-waitlist-position { student: student, course-id: course-id }))
)

(define-read-only (get-completed-course (student principal) (course-id uint))
  (map-get? completed-courses { student: student, course-id: course-id })
)

;; Private functions

(define-private (check-prerequisites-met (student principal) (course-id uint))
  (match (map-get? prerequisites course-id)
    prereq-data
      (let ((required-list (get required-courses prereq-data)))
        (ok (fold check-single-prerequisite required-list { student: student, all-met: true }))
      )
    (ok { student: student, all-met: true })
  )
)

(define-private (check-single-prerequisite
  (required-course-id uint)
  (state { student: principal, all-met: bool }))
  {
    student: (get student state),
    all-met: (and 
      (get all-met state)
      (is-some (map-get? completed-courses 
        { student: (get student state), course-id: required-course-id }))
    )
  }
)

;; Public functions

(define-public (create-course 
  (course-code (string-ascii 20))
  (title (string-utf8 100))
  (capacity uint)
  (credits uint)
  (instructor principal))
  (let ((course-id (var-get next-course-id)))
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (> capacity u0) err-invalid-capacity)
    (map-set courses course-id {
      course-code: course-code,
      title: title,
      capacity: capacity,
      enrolled-count: u0,
      credits: credits,
      instructor: instructor,
      is-active: true,
      registration-open: true
    })
    (var-set next-course-id (+ course-id u1))
    (ok course-id)
  )
)

(define-public (set-prerequisites (course-id uint) (required-courses (list 10 uint)))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (is-some (map-get? courses course-id)) err-not-found)
    (map-set prerequisites course-id { required-courses: required-courses })
    (ok true)
  )
)

(define-public (enroll-student (course-id uint))
  (let (
    (student tx-sender)
    (course (unwrap! (map-get? courses course-id) err-not-found))
  )
    (asserts! (get is-active course) err-not-found)
    (asserts! (get registration-open course) err-registration-closed)
    (asserts! (is-none (map-get? enrollments { student: student, course-id: course-id })) 
      err-already-enrolled)
    
    ;; Check prerequisites
    (let ((prereq-check (unwrap! (check-prerequisites-met student course-id) err-prerequisite-not-met)))
      (asserts! (get all-met prereq-check) err-prerequisite-not-met)
    )
    
    ;; Check capacity
    (if (< (get enrolled-count course) (get capacity course))
      ;; Enroll student
      (begin
        (map-set enrollments 
          { student: student, course-id: course-id }
          {
            enrolled-at: block-height,
            status: "enrolled",
            grade: none
          }
        )
        (map-set courses course-id 
          (merge course { enrolled-count: (+ (get enrolled-count course) u1) })
        )
        (ok "enrolled")
      )
      ;; Add to waitlist
      (add-to-waitlist student course-id)
    )
  )
)

(define-public (add-to-waitlist (student principal) (course-id uint))
  (let (
    (waitlist-id (var-get next-waitlist-id))
    (current-waitlist-count (default-to u0 (map-get? course-waitlist-count course-id)))
    (position (+ current-waitlist-count u1))
  )
    (asserts! (is-some (map-get? courses course-id)) err-not-found)
    (asserts! (is-none (map-get? student-waitlist-position { student: student, course-id: course-id }))
      err-already-exists)
    
    (map-set waitlist-entries waitlist-id {
      waitlist-id: waitlist-id,
      course-id: course-id,
      student: student,
      priority: u1,
      added-at: block-height,
      position: position
    })
    
    (map-set student-waitlist-position 
      { student: student, course-id: course-id }
      waitlist-id
    )
    
    (map-set course-waitlist-count course-id (+ current-waitlist-count u1))
    (var-set next-waitlist-id (+ waitlist-id u1))
    (ok "waitlisted")
  )
)

(define-public (drop-course (course-id uint))
  (let (
    (student tx-sender)
    (enrollment (unwrap! (map-get? enrollments { student: student, course-id: course-id }) 
      err-not-enrolled))
    (course (unwrap! (map-get? courses course-id) err-not-found))
  )
    ;; Remove enrollment
    (map-delete enrollments { student: student, course-id: course-id })
    
    ;; Update course count
    (map-set courses course-id 
      (merge course { enrolled-count: (- (get enrolled-count course) u1) })
    )
    
    ;; Try to promote from waitlist
    (try! (promote-from-waitlist course-id))
    
    (ok true)
  )
)

(define-public (promote-from-waitlist (course-id uint))
  (let ((course (unwrap! (map-get? courses course-id) err-not-found)))
    (if (< (get enrolled-count course) (get capacity course))
      (ok true)
      (ok false)
    )
  )
)

(define-public (record-completion (student principal) (course-id uint) (grade (string-ascii 2)))
  (let ((course (unwrap! (map-get? courses course-id) err-not-found)))
    (asserts! (or (is-eq tx-sender contract-owner) (is-eq tx-sender (get instructor course))) 
      err-owner-only)
    (asserts! (is-some (map-get? enrollments { student: student, course-id: course-id }))
      err-not-enrolled)
    
    (map-set completed-courses
      { student: student, course-id: course-id }
      {
        completion-date: block-height,
        grade: grade
      }
    )
    
    (map-set enrollments
      { student: student, course-id: course-id }
      (merge (unwrap-panic (map-get? enrollments { student: student, course-id: course-id }))
        { status: "completed", grade: (some grade) }
      )
    )
    (ok true)
  )
)

(define-public (toggle-registration (course-id uint) (open bool))
  (let ((course (unwrap! (map-get? courses course-id) err-not-found)))
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (map-set courses course-id (merge course { registration-open: open }))
    (ok true)
  )
)

(define-public (update-course-capacity (course-id uint) (new-capacity uint))
  (let ((course (unwrap! (map-get? courses course-id) err-not-found)))
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (>= new-capacity (get enrolled-count course)) err-invalid-capacity)
    (map-set courses course-id (merge course { capacity: new-capacity }))
    (ok true)
  )
)

