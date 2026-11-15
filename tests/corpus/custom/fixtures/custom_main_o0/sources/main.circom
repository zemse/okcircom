pragma circom 2.2.3;
pragma custom_templates;

// The main component is a custom template: its signals all keep their wires.
template custom Main(n) {
    signal input a[n];
    signal input b;
    signal output o;
    o <-- a[0] * b + a[n - 1];
}

component main {public [a]} = Main(3);
