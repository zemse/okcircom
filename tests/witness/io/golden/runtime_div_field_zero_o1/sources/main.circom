pragma circom 2.2.3;

// Run-time field division by zero: the reference's Fr_div yields 0 in templates and functions.
function fieldDiv(a, b) {
    return a / b;
}

template DivisionByZero() {
    signal input a;
    signal input b;
    signal output q[5];
    q[0] <-- a / b;
    q[1] <-- fieldDiv(a, b);
    q[2] <-- b / b;
    q[3] <-- a / (b + 3);
    var r = 1;
    r /= b;
    q[4] <-- r + 7;
    log("q", q[0], q[1], q[2], q[3], q[4]);
}

component main = DivisionByZero();
