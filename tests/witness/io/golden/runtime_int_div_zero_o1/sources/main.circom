pragma circom 2.2.3;

// Run-time integer division by zero in a template traps in the reference.
template IntegerDivisionByZero() {
    signal input a;
    signal input b;
    signal output q;
    log("before", a);
    q <-- a \ b;
    log("after", q);
}

component main = IntegerDivisionByZero();
