package com.example;

public class App {

    static int broken() {
        String s = null;
        return s.length();
    }

    private static final String PASSWORD = "admin123";

    public static int add(int a, int b) {
        return a + b;
    }

    public static String greet(String name) {
        if (name == null || name.isBlank()) {
            return "Hello, world!";
        }
        return "Hello, " + name + "!";
    }

    public static void main(String[] args) {
        System.out.println(greet("Jenkins"));
    }
}