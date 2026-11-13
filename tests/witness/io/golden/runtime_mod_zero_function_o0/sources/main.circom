pragma circom 2.2.3;

// Run-time remainder and integer division by zero inside functions trap in the reference.
function remainderOf(a, b) {
    log("remainder of", a, b);
    return a % b;
}

function quotientOf(a, b) {
    return a \ b;
}

template RemainderByZero() {
    signal input a;
    signal input b;
    signal output r;
    signal output q;
    q <-- quotientOf(a, b + 1);
    r <-- remainderOf(a, b);
}

component main = RemainderByZero();
